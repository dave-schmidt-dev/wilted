"""Gemini Helium ad finding and spelling requests for the prepare job.

The prepare job sends only the prompts the Mac's request allows. Replies are
validated here (or stored raw for spelling); text, URLs, project IDs and tokens
never appear in output, errors or logs.
"""

from __future__ import annotations

import json
import math
import re
import threading
import time
import urllib.error
import urllib.request
from decimal import Decimal, ROUND_HALF_EVEN
from typing import Callable, Mapping, Sequence

from Server import labeller_reply


MODEL = "gemini-helium"
DEFAULT_ENDPOINT = "https://aiplatform.googleapis.com"
DEFAULT_METADATA = "http://metadata.google.internal"
TOKEN_PATH = "/computeMetadata/v1/instance/service-accounts/default/token"
PROJECT_PATH = "/computeMetadata/v1/project/project-id"
MAX_OUTPUT_TOKENS = 8192
THINKING_LEVEL = "LOW"
MODEL_BUDGET_SECONDS = 600.0
MAX_REQUEST_SECONDS = 300.0
RETRY_INITIAL_SECONDS = 2.0
RETRY_MAX_SECONDS = 60.0
MAX_RETRY_ATTEMPTS = 16
MAX_ACCESS_ATTEMPTS = 3
MAX_REPLY_BYTES = 262_144
MAX_RESPONSE_BYTES = 4 * 1024 * 1024
ACCESS_TEXT = "Count these access tokens."
_RETRY_STATUSES = frozenset({429, 500, 502, 503, 504})
_PROJECT_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\Z")
_PURPOSES = frozenset({"ads", "spelling"})


class GeminiRejected(ValueError):
    """A fixed failure identifier for one model operation."""

    def __init__(self, code: str = "temporary") -> None:
        super().__init__(code)
        self.code = code


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow a redirect: the bearer token must stay on its host."""

    def redirect_request(self, *args, **kwargs):
        return None


class _Dropped(Exception):
    """A request was sent but no complete response arrived."""


class _NoBudget(Exception):
    """The shared model time budget is exhausted."""


class _MetaError(Exception):
    def __init__(self, code: str, retry_after: float | None = None) -> None:
        super().__init__(code)
        self.code = code
        self.retry_after = retry_after


class ModelBudget:
    """Elapsed model time only; download and transcription time is paused out."""

    def __init__(self, seconds: float = MODEL_BUDGET_SECONDS,
                 clock: Callable[[], float] = time.monotonic) -> None:
        self._limit = float(seconds)
        self._clock = clock
        self._spent = 0.0
        self._active_since: float | None = None
        self._lock = threading.Lock()

    def resume(self) -> None:
        with self._lock:
            if self._active_since is None:
                self._active_since = self._clock()

    def pause(self) -> None:
        with self._lock:
            if self._active_since is not None:
                self._spent += max(0.0, self._clock() - self._active_since)
                self._active_since = None

    def elapsed(self) -> float:
        with self._lock:
            value = self._spent
            if self._active_since is not None:
                value += max(0.0, self._clock() - self._active_since)
            return value

    def remaining(self) -> float:
        return max(0.0, self._limit - self.elapsed())


def _reject_constant(_value: str) -> object:
    raise ValueError("invalid constant")


def _parse_json(body: bytes) -> object | None:
    try:
        return json.loads(body.decode("utf-8"), parse_constant=_reject_constant)
    except (UnicodeDecodeError, ValueError, TypeError, RecursionError):
        return None


def _headers_tuple(headers: object) -> tuple[tuple[str, str], ...]:
    if headers is None:
        return ()
    try:
        items = headers.items() if hasattr(headers, "items") else headers
        return tuple((str(key), str(value)) for key, value in items)  # type: ignore[union-attr]
    except Exception:
        return ()


def _header(headers: Sequence[tuple[str, str]], name: str) -> str | None:
    lowered = name.lower()
    for key, value in headers:
        if key.lower() == lowered:
            return value
    return None


def _retry_after(headers: Sequence[tuple[str, str]]) -> float | None:
    value = _header(headers, "retry-after")
    if value is None:
        return None
    try:
        seconds = float(value.strip())
    except (AttributeError, ValueError):
        return None
    if not math.isfinite(seconds) or seconds < 0:
        return None
    return seconds


def _number(value: object) -> int | None:
    if type(value) is bool:
        return None
    if type(value) is int and value >= 0:
        return value
    if type(value) is float and math.isfinite(value) and value >= 0 and value.is_integer():
        return int(value)
    return None


def _usage(document: object) -> tuple[int, int, int]:
    if not isinstance(document, dict):
        return 0, 0, 0
    meta = document.get("usageMetadata")
    if not isinstance(meta, dict):
        return 0, 0, 0
    return (
        _number(meta.get("promptTokenCount", 0)) or 0,
        _number(meta.get("candidatesTokenCount", 0)) or 0,
        _number(meta.get("thoughtsTokenCount", 0)) or 0,
    )


def _total_tokens(body: bytes) -> int | None:
    document = _parse_json(body)
    if not isinstance(document, dict):
        return None
    return _number(document.get("totalTokens"))


def _reply_text(document: object) -> str | None:
    if not isinstance(document, dict):
        return None
    candidates = document.get("candidates")
    if not isinstance(candidates, list) or len(candidates) != 1:
        return None
    candidate = candidates[0]
    if not isinstance(candidate, dict) or candidate.get("finishReason") != "STOP":
        return None
    content = candidate.get("content")
    if not isinstance(content, dict):
        return None
    parts = content.get("parts")
    if not isinstance(parts, list):
        return None
    texts: list[str] = []
    for part in parts:
        if not isinstance(part, dict):
            return None
        if "functionCall" in part or "function_call" in part:
            return None
        if part.get("thought") is True:
            continue
        text = part.get("text", "")
        if text is None:
            text = ""
        if not isinstance(text, str):
            return None
        texts.append(text)
    return "".join(texts)


def _seconds(value: object) -> str:
    # Match Swift's POSIX "%.2f" formatting at half-centisecond ties.
    return format(Decimal(str(value)).quantize(Decimal("0.01"), rounding=ROUND_HALF_EVEN), ".2f")


def _cue_parts(cue: object) -> tuple[object, object, object, str]:
    if isinstance(cue, Mapping):
        return cue["id"], cue["start"], cue["end"], str(cue["text"])
    return cue.id, cue.start, cue.end, str(cue.text)  # type: ignore[attr-defined]


def build_ad_prompt(header: str, cues: Sequence[object]) -> str:
    """Append ``#id [start-end] text`` lines exactly as Swift formats them."""
    lines = [header]
    for cue in cues:
        cue_id, start, end, text = _cue_parts(cue)
        lines.append(f"#{cue_id} [{_seconds(start)}-{_seconds(end)}] {text.strip()}\n")
    return "".join(lines)


def build_spelling_prompt(header: str, cues: Sequence[object]) -> str:
    """Append numbered transcript lines exactly as Swift formats them."""
    lines = [header]
    for index, cue in enumerate(cues):
        _id, _start, _end, text = _cue_parts(cue)
        lines.append(f"{index + 1}. {text.strip()}\n")
    return "".join(lines)


class GeminiClient:
    """One run's Gemini client: metadata auth, retries, shared budget and usage."""

    def __init__(self, *, metadata: str = DEFAULT_METADATA,
                 endpoint: str = DEFAULT_ENDPOINT,
                 sleep: Callable[[float], None] = time.sleep,
                 clock: Callable[[], float] = time.monotonic,
                 opener: object | None = None,
                 budget_seconds: float = MODEL_BUDGET_SECONDS) -> None:
        self._metadata = metadata.rstrip("/")
        self._endpoint = endpoint.rstrip("/")
        self._sleep = sleep
        self._clock = clock
        self._opener = opener or urllib.request.build_opener(
            urllib.request.ProxyHandler({}), _NoRedirect)
        self._budget = ModelBudget(budget_seconds, clock)
        self._token = ""
        self._token_expires = 0.0
        self._project = ""
        self._cache_lock = threading.Lock()
        self._state_lock = threading.Lock()
        self._usage_rows: list[tuple[int, dict[str, object]]] = []
        self._next_order = 0
        self._unanswered = 0
        self._requested = False

    # MARK: - Budget and run state

    def resume_budget(self) -> None:
        self._budget.resume()

    def pause_budget(self) -> None:
        self._budget.pause()

    def reserve_orders(self, count: int) -> list[int]:
        with self._state_lock:
            orders = list(range(self._next_order, self._next_order + count))
            self._next_order += count
            return orders

    @property
    def usage(self) -> list[dict[str, object]]:
        with self._state_lock:
            rows = sorted(self._usage_rows, key=lambda item: item[0])
            return [dict(row) for _order, row in rows]

    @property
    def unanswered_requests(self) -> int:
        with self._state_lock:
            return self._unanswered

    @property
    def requested(self) -> bool:
        with self._state_lock:
            return self._requested

    def _mark_requested(self) -> None:
        with self._state_lock:
            self._requested = True

    def _record_usage(self, order: int, purpose: str, counts: tuple[int, int, int]) -> None:
        prompt, answer, thinking = counts
        row = {"purpose": purpose, "promptTokens": prompt,
               "answerTokens": answer, "thinkingTokens": thinking}
        with self._state_lock:
            self._usage_rows.append((order, row))

    def _count_unanswered(self) -> None:
        with self._state_lock:
            self._unanswered += 1

    # MARK: - HTTP and metadata

    def _remaining_timeout(self) -> float:
        remaining = self._budget.remaining()
        if remaining <= 0:
            raise _NoBudget()
        return min(MAX_REQUEST_SECONDS, remaining)

    def _open_raw(self, request: urllib.request.Request,
                  timeout: float) -> tuple[int, tuple[tuple[str, str], ...], bytes]:
        try:
            response = self._opener.open(request, timeout=timeout)  # type: ignore[attr-defined]
        except urllib.error.HTTPError as error:
            status = int(getattr(error, "code", 0))
            headers = _headers_tuple(getattr(error, "headers", None))
            try:
                error.close()
            except Exception:
                pass
            return status, headers, b""
        except Exception:
            raise _Dropped() from None
        try:
            try:
                status = int(response.status)
            except Exception:
                status = int(response.getcode())
            headers = _headers_tuple(getattr(response, "headers", None))
            # A longer body is cut here, no longer parses, and counts as unusable.
            body = response.read(MAX_RESPONSE_BYTES)
            return status, headers, body
        except Exception:
            raise _Dropped() from None
        finally:
            close = getattr(response, "close", None)
            if callable(close):
                try:
                    close()
                except Exception:
                    pass

    def _metadata_get(self, path: str) -> tuple[int, tuple[tuple[str, str], ...], bytes]:
        timeout = self._remaining_timeout()
        request = urllib.request.Request(
            self._metadata + path, method="GET", headers={"Metadata-Flavor": "Google"})
        try:
            return self._open_raw(request, timeout)
        except _Dropped:
            raise _MetaError("temporary") from None

    @staticmethod
    def _metadata_refused(status: int, headers: Sequence[tuple[str, str]]) -> _MetaError:
        if status in {401, 403, 404}:
            return _MetaError("ai-unavailable")
        if status == 429:
            return _MetaError("rate-limited", _retry_after(headers))
        return _MetaError("temporary")

    def _access_token(self) -> str:
        with self._cache_lock:
            if self._token and self._clock() < self._token_expires - 60:
                return self._token
        status, headers, body = self._metadata_get(TOKEN_PATH)
        if status != 200:
            raise self._metadata_refused(status, headers)
        try:
            info = json.loads(body.decode("utf-8"))
            token = info["access_token"]
            lifetime = float(info["expires_in"])
        except Exception:
            raise _MetaError("temporary") from None
        if not isinstance(token, str) or not token or not math.isfinite(lifetime):
            raise _MetaError("temporary")
        with self._cache_lock:
            self._token, self._token_expires = token, self._clock() + lifetime
        return token

    def _project_id(self) -> str:
        with self._cache_lock:
            if self._project:
                return self._project
        status, headers, body = self._metadata_get(PROJECT_PATH)
        if status != 200:
            raise self._metadata_refused(status, headers)
        try:
            project = body.decode("utf-8").strip()
        except UnicodeDecodeError:
            raise _MetaError("temporary") from None
        if not _PROJECT_ID.fullmatch(project):
            raise _MetaError("temporary")
        with self._cache_lock:
            self._project = project
        return project

    def _model_request(self, action: str, prompt: str) -> tuple[int, tuple[tuple[str, str], ...], bytes]:
        token = self._access_token()
        project = self._project_id()
        if action == "countTokens":
            payload: dict[str, object] = {
                "contents": [{"role": "user", "parts": [{"text": prompt}]}],
            }
        else:
            payload = {
                "contents": [{"role": "user", "parts": [{"text": prompt}]}],
                "generationConfig": {
                    "thinkingConfig": {"thinkingLevel": THINKING_LEVEL},
                    "maxOutputTokens": MAX_OUTPUT_TOKENS,
                },
            }
        try:
            data = json.dumps(payload, sort_keys=True, separators=(",", ":"),
                              ensure_ascii=False, allow_nan=False).encode("utf-8")
        except (TypeError, ValueError, UnicodeEncodeError):
            raise GeminiRejected("refused") from None
        url = (f"{self._endpoint}/v1/projects/{project}/locations/global/publishers/"
               f"google/models/{MODEL}:{action}")
        request = urllib.request.Request(
            url, data=data, method="POST",
            headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
        timeout = self._remaining_timeout()
        return self._open_raw(request, timeout)

    def _wait_retry(self, backoff: float, retry_after: float | None) -> float | None:
        """Wait before another attempt, or None when the budget forbids it."""
        remaining = self._budget.remaining()
        if remaining <= 0:
            return None
        if retry_after is not None:
            if retry_after > remaining:
                return None
            wait = max(backoff, retry_after)
        else:
            wait = backoff
        if wait >= remaining:
            return None
        self._sleep(wait)
        return min(RETRY_MAX_SECONDS, backoff * 2.0)

    # MARK: - Public requests

    def check_access(self) -> bool:
        """Probe with one short countTokens call; auth refusal stops the run."""
        self._budget.resume()
        self._mark_requested()
        backoff = RETRY_INITIAL_SECONDS
        attempts = 0
        while attempts < MAX_ACCESS_ATTEMPTS:
            attempts += 1
            try:
                status, headers, body = self._model_request("countTokens", ACCESS_TEXT)
            except _NoBudget:
                return False
            except _MetaError as error:
                if error.code == "ai-unavailable":
                    raise GeminiRejected("ai-unavailable") from None
                if attempts >= MAX_ACCESS_ATTEMPTS:
                    return False
                next_backoff = self._wait_retry(backoff, error.retry_after)
                if next_backoff is None:
                    return False
                backoff = next_backoff
                continue
            except _Dropped:
                if attempts >= MAX_ACCESS_ATTEMPTS:
                    return False
                next_backoff = self._wait_retry(backoff, None)
                if next_backoff is None:
                    return False
                backoff = next_backoff
                continue
            except GeminiRejected:
                return False
            if status in {401, 403, 404}:
                raise GeminiRejected("ai-unavailable")
            if status == 200 and _total_tokens(body) is not None:
                return True
            if status in _RETRY_STATUSES:
                retry_after = _retry_after(headers)
                if retry_after is not None and retry_after > self._budget.remaining():
                    return False
            else:
                retry_after = None
            if attempts >= MAX_ACCESS_ATTEMPTS:
                return False
            next_backoff = self._wait_retry(backoff, retry_after)
            if next_backoff is None:
                return False
            backoff = next_backoff
        return False

    def count_tokens(self, prompt: str) -> int:
        """Return the full prompt's token count, or raise a fixed failure."""
        self._budget.resume()
        self._mark_requested()
        backoff = RETRY_INITIAL_SECONDS
        attempts = 0
        last_code = "temporary"
        while attempts < MAX_RETRY_ATTEMPTS:
            attempts += 1
            try:
                status, headers, body = self._model_request("countTokens", prompt)
            except _NoBudget:
                raise GeminiRejected(last_code) from None
            except _MetaError as error:
                last_code = "refused" if error.code == "ai-unavailable" else error.code
                if attempts >= MAX_RETRY_ATTEMPTS:
                    raise GeminiRejected(last_code) from None
                next_backoff = self._wait_retry(backoff, error.retry_after)
                if next_backoff is None:
                    raise GeminiRejected(last_code) from None
                backoff = next_backoff
                continue
            except _Dropped:
                last_code = "temporary"
                if attempts >= MAX_RETRY_ATTEMPTS:
                    raise GeminiRejected(last_code) from None
                next_backoff = self._wait_retry(backoff, None)
                if next_backoff is None:
                    raise GeminiRejected(last_code) from None
                backoff = next_backoff
                continue
            if status == 200:
                total = _total_tokens(body)
                if total is None:
                    raise GeminiRejected("unusable-answer")
                return total
            if status in _RETRY_STATUSES:
                last_code = "rate-limited" if status == 429 else "temporary"
                if attempts >= MAX_RETRY_ATTEMPTS:
                    raise GeminiRejected(last_code) from None
                next_backoff = self._wait_retry(backoff, _retry_after(headers))
                if next_backoff is None:
                    raise GeminiRejected(last_code) from None
                backoff = next_backoff
                continue
            if status in {401, 403, 404} or status < 500:
                raise GeminiRejected("refused")
            raise GeminiRejected("temporary")
        raise GeminiRejected(last_code)

    def generate(self, prompt: str, *, purpose: str,
                 order: int | None = None) -> str:
        """Send one generateContent request and return its usable reply text."""
        if purpose not in _PURPOSES:
            raise ValueError("invalid_purpose")
        self._budget.resume()
        self._mark_requested()
        if order is None:
            order = self.reserve_orders(1)[0]
        backoff = RETRY_INITIAL_SECONDS
        attempts = 0
        last_code = "temporary"
        while attempts < MAX_RETRY_ATTEMPTS:
            attempts += 1
            try:
                status, headers, body = self._model_request("generateContent", prompt)
            except _NoBudget:
                raise GeminiRejected(last_code) from None
            except _MetaError as error:
                last_code = "refused" if error.code == "ai-unavailable" else error.code
                if attempts >= MAX_RETRY_ATTEMPTS:
                    raise GeminiRejected(last_code) from None
                next_backoff = self._wait_retry(backoff, error.retry_after)
                if next_backoff is None:
                    raise GeminiRejected(last_code) from None
                backoff = next_backoff
                continue
            except _Dropped:
                self._count_unanswered()
                last_code = "temporary"
                if attempts >= MAX_RETRY_ATTEMPTS:
                    raise GeminiRejected(last_code) from None
                next_backoff = self._wait_retry(backoff, None)
                if next_backoff is None:
                    raise GeminiRejected(last_code) from None
                backoff = next_backoff
                continue
            if status == 200:
                document = _parse_json(body)
                self._record_usage(order, purpose, _usage(document))
                reply = _reply_text(document)
                if reply is None:
                    raise GeminiRejected("unusable-answer")
                try:
                    encoded = reply.encode("utf-8")
                except UnicodeEncodeError:
                    raise GeminiRejected("unusable-answer") from None
                if len(encoded) > MAX_REPLY_BYTES:
                    raise GeminiRejected("reply-too-large")
                return reply
            if status in _RETRY_STATUSES:
                last_code = "rate-limited" if status == 429 else "temporary"
                if attempts >= MAX_RETRY_ATTEMPTS:
                    raise GeminiRejected(last_code) from None
                next_backoff = self._wait_retry(backoff, _retry_after(headers))
                if next_backoff is None:
                    raise GeminiRejected(last_code) from None
                backoff = next_backoff
                continue
            if status in {401, 403, 404} or status < 500:
                raise GeminiRejected("refused")
            raise GeminiRejected("temporary")
        raise GeminiRejected(last_code)


def _failed_ads(code: str) -> dict[str, object]:
    return {"outcome": "failed", "failure": code, "breaks": [], "rejected": []}


def _run_ads(client: GeminiClient, header: str, cues: Sequence[object],
             duration: float, token_budget: int) -> dict[str, object]:
    try:
        prompt = build_ad_prompt(header, cues)
        if client.count_tokens(prompt) > token_budget:
            raise GeminiRejected("prompt-too-large")
        reply = client.generate(prompt, purpose="ads")
        try:
            parsed = labeller_reply.parse_reply(reply, cues, duration)
        except labeller_reply.LabellerReplyRejected:
            raise GeminiRejected("unusable-answer") from None
    except GeminiRejected as error:
        return _failed_ads(error.code)
    except Exception:
        return _failed_ads("temporary")
    return {
        "outcome": "checked",
        "failure": None,
        "breaks": [row.as_dict() for row in parsed.breaks],
        "rejected": [row.as_dict() for row in parsed.rejected],
    }


def _run_spelling(client: GeminiClient, header: str, cues: Sequence[object],
                  token_budget: int) -> dict[str, object]:
    result: dict[str, object] = {"requested": True, "replies": [None, None],
                                 "failures": [None, None]}
    try:
        prompt = build_spelling_prompt(header, cues)
        if client.count_tokens(prompt) > token_budget:
            raise GeminiRejected("prompt-too-large")
    except GeminiRejected as error:
        result["failures"] = [error.code, error.code]
        return result
    except Exception:
        result["failures"] = ["temporary", "temporary"]
        return result

    orders = client.reserve_orders(2)

    replies: list[str | None] = [None, None]
    failures: list[str | None] = ["temporary", "temporary"]

    def request(index: int) -> None:
        try:
            replies[index] = client.generate(prompt, purpose="spelling", order=orders[index])
            failures[index] = None
        except GeminiRejected as error:
            failures[index] = error.code
        except Exception:
            pass  # stays "temporary"

    # Plain threads: concurrent.futures imports the standard "queue" module, which
    # Server/queue.py hides when the Server directory itself is on the path.
    second = threading.Thread(target=request, args=(1,), name="wilted-gemini-1")
    second.start()
    request(0)
    second.join()
    result["replies"], result["failures"] = replies, failures
    return result


def analyze_episode(client: GeminiClient, cues: Sequence[object], duration: float,
                    token_budget: int, *, ad_header: str | None = None,
                    spelling_header: str | None = None,
                    stage: Callable[[str], None] | None = None) -> dict[str, object]:
    """Run the ad then spelling stages the request allowed; failures never stop."""
    ads: dict[str, object] = {"outcome": "off", "failure": None, "breaks": [], "rejected": []}
    spelling: dict[str, object] = {"requested": False, "replies": [], "failures": []}
    if ad_header is not None:
        if stage is not None:
            stage("finding-ads")
        ads = _run_ads(client, ad_header, cues, duration, token_budget)
    if spelling_header is not None:
        if stage is not None:
            stage("spelling")
        spelling = _run_spelling(client, spelling_header, cues, token_budget)
    return {"ads": ads, "spelling": spelling}
