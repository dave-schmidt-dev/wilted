"""Offline tests for Gemini Helium calls and their prepare-job integration."""

from __future__ import annotations

import io
import json
import threading
import unittest
import urllib.error
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from Server import gemini, prepare_job
from Server.cues import Cue
from Server.public_fetch import FetchRejected
from Server.speech import SpeechTranscript
from Server.tests import test_prepare_job as base


TOKEN_PATH = "/computeMetadata/v1/instance/service-accounts/default/token"
PROJECT_PATH = "/computeMetadata/v1/project/project-id"
MODEL_URL = ("https://aiplatform.googleapis.com/v1/projects/fixture-project/locations/"
             "global/publishers/google/models/gemini-helium")
AD_HEADER = "AD PROMPT MARKER\nTRANSCRIPT:\n"
SPELL_HEADER = "SPELL PROMPT MARKER\nTRANSCRIPT:\n"
REPLY_JSON = (
    '{"breaks":[{"startSegment":0,"endSegment":0,"kind":"sponsor",'
    '"label":"must-cut","advertisers":["Invented Sponsor"]}]}'
)


class FakeClock:
    def __init__(self, now: float = 0.0) -> None:
        self.now = now

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class FakeSleep:
    def __init__(self, clock: FakeClock, *, advance: bool = True) -> None:
        self.clock = clock
        self.advance_clock = advance
        self.waits: list[float] = []
        self.lock = threading.Lock()

    def __call__(self, seconds: float) -> None:
        with self.lock:
            self.waits.append(seconds)
            if self.advance_clock:
                self.clock.advance(seconds)


class FakeResponse:
    def __init__(self, status: int, body: bytes = b"{}",
                 headers: dict[str, str] | None = None) -> None:
        self.status = status
        self.body = body
        self.headers = headers or {}

    def read(self, size: int) -> bytes:
        return self.body[:size]

    def close(self) -> None:
        pass


def _body(text: str = REPLY_JSON, *, prompt: int = 12, answer: int = 4,
          thinking: int = 3, finish: str = "STOP") -> bytes:
    document: dict[str, object] = {
        "candidates": [{
            "finishReason": finish,
            "content": {"role": "model", "parts": [{"text": text}]},
        }],
        "usageMetadata": {
            "promptTokenCount": prompt, "candidatesTokenCount": answer,
            "thoughtsTokenCount": thinking,
        },
    }
    return json.dumps(document).encode("utf-8")


class FakeModelOpener:
    """In-process metadata and Gemini endpoint stand-in that records calls."""

    def __init__(self) -> None:
        self.calls: list[dict[str, object]] = []
        self.model_calls: list[dict[str, object]] = []
        self.count_calls: list[dict[str, object]] = []
        self.generate_calls: list[dict[str, object]] = []
        self.lock = threading.Lock()
        self.count_handler = None
        self.generate_handler = None

    def open(self, request, timeout=None):
        headers = {key.lower(): value for key, value in request.header_items()}
        body = request.data or b""
        try:
            payload = json.loads(body.decode("utf-8")) if body else None
        except (UnicodeDecodeError, ValueError):
            payload = None
        info = {
            "url": request.full_url, "method": request.get_method(),
            "headers": headers, "body": body, "payload": payload,
            "timeout": timeout,
        }
        with self.lock:
            self.calls.append(info)
        if request.full_url == gemini.DEFAULT_METADATA + TOKEN_PATH:
            if headers.get("metadata-flavor") != "Google":
                return FakeResponse(403)
            return FakeResponse(200, json.dumps({
                "access_token": "fixture-token", "expires_in": 3600,
            }).encode())
        if request.full_url == gemini.DEFAULT_METADATA + PROJECT_PATH:
            if headers.get("metadata-flavor") != "Google":
                return FakeResponse(403)
            return FakeResponse(200, b"fixture-project\n")
        if ":countTokens" in request.full_url:
            info["kind"] = "count"
            with self.lock:
                self.model_calls.append(info)
                self.count_calls.append(info)
            handler = self.count_handler
            return self._respond(handler, info, (200, b'{"totalTokens":10}', {}))
        if ":generateContent" in request.full_url:
            info["kind"] = "generate"
            with self.lock:
                self.model_calls.append(info)
                self.generate_calls.append(info)
            handler = self.generate_handler
            return self._respond(handler, info, (200, _body(), {}))
        return FakeResponse(404)

    @staticmethod
    def _respond(handler, info, default):
        result = default if handler is None else handler(info)
        if isinstance(result, FakeResponse):
            return result
        status, body, headers = result
        return FakeResponse(status, body, headers)

    def prompts(self, kind: str) -> list[str]:
        calls = self.count_calls if kind == "count" else self.generate_calls
        return [call["payload"]["contents"][0]["parts"][0]["text"] for call in calls]


def _client(opener: FakeModelOpener | None = None, *, clock=None, sleep=None,
            endpoint=gemini.DEFAULT_ENDPOINT, metadata=gemini.DEFAULT_METADATA):
    opener = opener or FakeModelOpener()
    clock = clock or FakeClock()
    sleep = sleep or FakeSleep(clock)
    return gemini.GeminiClient(opener=opener, clock=clock, sleep=sleep,
                               endpoint=endpoint, metadata=metadata), opener, clock, sleep


class GeminiClientTests(unittest.TestCase):
    def test_generate_request_shape_auth_usable_part_and_usage(self) -> None:
        client, opener, _clock, _sleep = _client()
        reply_document = {
            "candidates": [{
                "finishReason": "STOP",
                "content": {"parts": [
                    {"text": "visible "},
                    {"thought": True, "text": "hidden "},
                    {"text": "reply"},
                ]},
            }],
            "usageMetadata": {
                "promptTokenCount": 15, "candidatesTokenCount": 6,
                "thoughtsTokenCount": 2,
            },
        }
        opener.generate_handler = lambda _info: (
            200, json.dumps(reply_document).encode(), {})
        self.assertEqual(client.generate("PROMPT TEXT", purpose="ads"), "visible reply")
        self.assertEqual(len(opener.generate_calls), 1)
        call = opener.generate_calls[0]
        self.assertEqual(call["url"], MODEL_URL + ":generateContent")
        self.assertEqual(call["method"], "POST")
        self.assertEqual(call["headers"]["authorization"], "Bearer fixture-token")
        self.assertIn("application/json", call["headers"]["content-type"])
        payload = call["payload"]
        self.assertEqual(set(payload), {"contents", "generationConfig"})
        self.assertEqual(payload["contents"], [
            {"role": "user", "parts": [{"text": "PROMPT TEXT"}]}])
        self.assertEqual(payload["generationConfig"], {
            "thinkingConfig": {"thinkingLevel": "LOW"}, "maxOutputTokens": 8192,
        })
        self.assertNotIn("tools", json.dumps(payload))
        self.assertEqual(client.usage, [{
            "purpose": "ads", "promptTokens": 15,
            "answerTokens": 6, "thinkingTokens": 2,
        }])
        self.assertEqual(client.unanswered_requests, 0)
        metadata_calls = [info for info in opener.calls
                          if info["url"].startswith(gemini.DEFAULT_METADATA)]
        self.assertEqual([info["url"] for info in metadata_calls], [
            gemini.DEFAULT_METADATA + TOKEN_PATH,
            gemini.DEFAULT_METADATA + PROJECT_PATH,
        ])
        self.assertTrue(all(info["headers"].get("metadata-flavor") == "Google"
                            for info in metadata_calls))

    def test_unusable_answers_are_not_retried_and_record_counts(self) -> None:
        cases = {
            "truncated": _body("partial", finish="MAX_TOKENS"),
            "blocked": json.dumps({
                "promptFeedback": {"blockReason": "SAFETY"},
                "usageMetadata": {"promptTokenCount": 7, "candidatesTokenCount": 0},
            }).encode(),
            "two candidates": json.dumps({"candidates": [
                {"finishReason": "STOP", "content": {"parts": [{"text": "a"}]}},
                {"finishReason": "STOP", "content": {"parts": [{"text": "b"}]}},
            ]}).encode(),
            "no candidate": b"{}",
            "bad json": b"{not json",
            "function call": json.dumps({"candidates": [{
                "finishReason": "STOP",
                "content": {"parts": [{"functionCall": {"name": "read_file"}}]},
            }]}).encode(),
        }
        for name, body in cases.items():
            with self.subTest(case=name):
                client, opener, _clock, _sleep = _client()
                opener.generate_handler = lambda _info, value=body: (200, value, {})
                with self.assertRaises(gemini.GeminiRejected) as caught:
                    client.generate("PROMPT", purpose="ads")
                self.assertEqual(caught.exception.code, "unusable-answer")
                self.assertEqual(len(opener.generate_calls), 1)
                self.assertEqual(len(client.usage), 1)
                self.assertEqual(client.usage[0]["purpose"], "ads")

    def test_reply_limit_is_262144_utf8_bytes(self) -> None:
        client, opener, _clock, _sleep = _client()
        opener.generate_handler = lambda _info: (200, _body("x" * 262_145), {})
        with self.assertRaises(gemini.GeminiRejected) as caught:
            client.generate("PROMPT", purpose="ads")
        self.assertEqual(caught.exception.code, "reply-too-large")
        self.assertEqual(len(client.usage), 1)
        self.assertEqual(len(opener.generate_calls), 1)
        opener.generate_handler = lambda _info: (200, _body("x" * 262_144), {})
        self.assertEqual(len(client.generate("PROMPT", purpose="spelling")), 262_144)

    def test_oversized_response_is_cut_at_the_read_limit_and_unusable(self) -> None:
        client, opener, _clock, _sleep = _client()
        opener.generate_handler = lambda _info: (
            200, _body("x" * gemini.MAX_RESPONSE_BYTES), {})
        with self.assertRaises(gemini.GeminiRejected) as caught:
            client.generate("PROMPT", purpose="ads")
        self.assertEqual(caught.exception.code, "unusable-answer")
        self.assertEqual(len(opener.generate_calls), 1)

    def test_two_429_replies_then_valid_reply_retry_with_growing_waits(self) -> None:
        client, opener, clock, sleep = _client()
        responses = [
            (429, b"{}", {"Retry-After": "3"}),
            (429, b"{}", {}),
            (200, _body("ok", prompt=9, answer=2, thinking=1), {}),
        ]
        opener.generate_handler = lambda _info: responses.pop(0)
        self.assertEqual(client.generate("PROMPT", purpose="ads"), "ok")
        self.assertEqual(len(opener.generate_calls), 3)
        self.assertEqual(sleep.waits, [3.0, 4.0])
        self.assertEqual(clock.now, 7.0)
        self.assertEqual(len(client.usage), 1)
        self.assertEqual(client.usage[0]["promptTokens"], 9)

    def test_permanent_429_ends_within_retry_limit(self) -> None:
        clock = FakeClock()
        sleep = FakeSleep(clock, advance=False)
        client, opener, _clock, _sleep = _client(clock=clock, sleep=sleep)
        opener.generate_handler = lambda _info: (429, b"{}", {})
        with self.assertRaises(gemini.GeminiRejected) as caught:
            client.generate("PROMPT", purpose="ads")
        self.assertEqual(caught.exception.code, "rate-limited")
        self.assertLessEqual(len(opener.generate_calls), gemini.MAX_RETRY_ATTEMPTS)
        self.assertEqual(len(opener.generate_calls), gemini.MAX_RETRY_ATTEMPTS)
        self.assertEqual(len(sleep.waits), gemini.MAX_RETRY_ATTEMPTS - 1)
        self.assertTrue(all(2.0 <= wait <= 60.0 for wait in sleep.waits))
        self.assertEqual(sleep.waits[:6], [2.0, 4.0, 8.0, 16.0, 32.0, 60.0])

    def test_retry_after_beyond_budget_ends_at_once_without_sleep(self) -> None:
        client, opener, _clock, sleep = _client()
        opener.generate_handler = lambda _info: (429, b"{}", {"Retry-After": "601"})
        with self.assertRaises(gemini.GeminiRejected) as caught:
            client.generate("PROMPT", purpose="ads")
        self.assertEqual(caught.exception.code, "rate-limited")
        self.assertEqual(len(opener.generate_calls), 1)
        self.assertEqual(sleep.waits, [])

    def test_dropped_reply_counts_unanswered_and_retries(self) -> None:
        client, opener, _clock, sleep = _client()
        attempts = [0]

        def handler(_info):
            attempts[0] += 1
            if attempts[0] == 1:
                raise TimeoutError("dropped")
            return 200, _body("ok"), {}

        opener.generate_handler = handler
        self.assertEqual(client.generate("PROMPT", purpose="ads"), "ok")
        self.assertEqual(client.unanswered_requests, 1)
        self.assertEqual(len(opener.generate_calls), 2)
        self.assertEqual(sleep.waits, [2.0])
        self.assertEqual(len(client.usage), 1)

    def test_http_error_retry_after_is_honored(self) -> None:
        client, opener, _clock, sleep = _client()
        attempts = [0]

        def handler(info):
            attempts[0] += 1
            if attempts[0] == 1:
                raise urllib.error.HTTPError(
                    info["url"], 503, "busy", {"Retry-After": "5"}, io.BytesIO(b""))
            return 200, _body("ok"), {}

        opener.generate_handler = handler
        self.assertEqual(client.generate("PROMPT", purpose="ads"), "ok")
        self.assertEqual(sleep.waits, [5.0])

    def test_access_check_auth_refusal_is_immediate_and_other_failures_try_three(self) -> None:
        for status in (401, 403, 404):
            with self.subTest(status=status):
                client, opener, _clock, sleep = _client()
                opener.count_handler = lambda _info, value=status: (value, b"{}", {})
                with self.assertRaises(gemini.GeminiRejected) as caught:
                    client.check_access()
                self.assertEqual(caught.exception.code, "ai-unavailable")
                self.assertEqual(len(opener.count_calls), 1)
                self.assertEqual(sleep.waits, [])

        client, opener, _clock, sleep = _client()
        opener.count_handler = lambda _info: (500, b"{}", {})
        self.assertFalse(client.check_access())
        self.assertEqual(len(opener.count_calls), 3)
        self.assertEqual(sleep.waits, [2.0, 4.0])
        self.assertEqual(opener.count_calls[0]["url"], MODEL_URL + ":countTokens")
        self.assertEqual(opener.count_calls[0]["payload"], {
            "contents": [{"role": "user", "parts": [{"text": gemini.ACCESS_TEXT}]}],
        })

    def test_access_check_can_recover_after_transient_failure(self) -> None:
        client, opener, _clock, _sleep = _client()
        responses = [(503, b"{}", {}), (200, b'{"totalTokens":5}', {})]
        opener.count_handler = lambda _info: responses.pop(0)
        self.assertTrue(client.check_access())
        self.assertEqual(len(opener.count_calls), 2)

    def test_count_tokens_failures_and_success(self) -> None:
        client, opener, _clock, _sleep = _client()
        opener.count_handler = lambda _info: (200, b'{"totalTokens":123}', {})
        self.assertEqual(client.count_tokens("LOREM"), 123)
        self.assertEqual(client.usage, [])
        self.assertEqual(opener.count_calls[0]["payload"], {
            "contents": [{"role": "user", "parts": [{"text": "LOREM"}]}],
        })
        opener.count_handler = lambda _info: (403, b"{}", {})
        with self.assertRaises(gemini.GeminiRejected) as caught:
            client.count_tokens("LOREM")
        self.assertEqual(caught.exception.code, "refused")
        opener.count_handler = lambda _info: (200, b"not json", {})
        with self.assertRaises(gemini.GeminiRejected) as caught:
            client.count_tokens("LOREM")
        self.assertEqual(caught.exception.code, "unusable-answer")

    def test_budget_pause_excludes_non_model_time(self) -> None:
        clock = FakeClock()
        budget = gemini.ModelBudget(600.0, clock)
        budget.resume()
        clock.advance(500.0)
        budget.pause()
        clock.advance(10_000.0)
        self.assertEqual(budget.remaining(), 100.0)
        budget.resume()
        clock.advance(10.0)
        self.assertEqual(budget.remaining(), 90.0)

    def test_prompt_builders_format_ad_and_spelling_lines(self) -> None:
        cues = [
            {"id": 2, "start": 0.0, "end": 10.4, "text": "  Hello there.  "},
            {"id": 3, "start": 10.4, "end": 12.3456, "text": "Second line."},
        ]
        self.assertEqual(
            gemini.build_ad_prompt("HEADER\nTRANSCRIPT:\n", cues),
            "HEADER\nTRANSCRIPT:\n#2 [0.00-10.40] Hello there.\n"
            "#3 [10.40-12.35] Second line.\n")
        self.assertEqual(
            gemini.build_spelling_prompt("HEADER\nTRANSCRIPT:\n", cues),
            "HEADER\nTRANSCRIPT:\n1. Hello there.\n2. Second line.\n")


class RawCueEngine:
    def transcribe_windows(self, windows, *, progress=None):
        for _offset, _pcm in windows:
            pass
        cues = (Cue(0, 0.12345, 0.98765, "rounded text"),)
        return SpeechTranscript(1.0, (), cues, "rounded text", {"model": "hash"})


class PrepareJobGeminiTests(unittest.TestCase):
    def _run(self, opener: FakeModelOpener, options: dict[str, str], *,
             clock=None, sleep=None, token_budget: int = 8192,
             audio_seconds: float = 5.0, pcm_seconds: float = 5.0,
             fetcher=None, engine_factory=None):
        clock = clock or FakeClock()
        sleep = sleep or FakeSleep(clock)
        client = gemini.GeminiClient(opener=opener, clock=clock, sleep=sleep)
        if "adPromptHeader" in options and "labellerPromptVersion" not in options:
            options = {**options, "labellerPromptVersion": "v1"}
        request = json.dumps({
            "schema": 1, "enclosureAddress": base.ADDRESS,
            "audioSeconds": audio_seconds, "tokenBudget": token_budget,
            "options": options,
        }).encode("utf-8")
        storage = base.FakeStorage({base.REQUEST: request})
        stdout, stderr = io.StringIO(), io.StringIO()
        render = list(base.render_patches())
        with patch.object(
                prepare_job.ffmpeg, "iter_pcm_windows",
                lambda path, media_type: iter([(0, base._pcm(pcm_seconds))])), \
                redirect_stdout(stdout), redirect_stderr(stderr):
            for context in render:
                context.start()
            try:
                status = prepare_job.main(
                    ["prepare", base.REQUEST_ID], base._env(), transport=storage,
                    fetcher=fetcher or base.FakeDownload(),
                    engine_factory=engine_factory or (lambda _path: base.FakeEngine()),
                    clock=clock, sleep=sleep, gemini_client=client)
            finally:
                for context in reversed(render):
                    context.stop()
        document = json.loads(storage.objects.get(base.RESULT, b"{}"))
        return status, stdout.getvalue(), stderr.getvalue(), storage, client, document

    @staticmethod
    def _stages(storage) -> list[str]:
        return [json.loads(event[2])["stage"] for event in storage.events
                if event[:2] == ("write", base.STATUS)]

    def test_auth_refusal_stops_before_download_and_no_prompt_makes_no_call(self) -> None:
        opener = FakeModelOpener()
        opener.count_handler = lambda _info: (403, b"{}", {})
        status, out, err, storage, _client_obj, document = self._run(
            opener, {"adPromptHeader": AD_HEADER})
        self.assertEqual(status, 2)
        self.assertEqual(document["failure"], "ai-unavailable")
        self.assertEqual(document["usage"], [])
        self.assertEqual(document["unansweredRequests"], 0)
        self.assertEqual(len(opener.count_calls), 1)
        self.assertEqual(len(opener.generate_calls), 0)
        self.assertIn("cloud-prepare.failed failure=ai-unavailable", out)
        self.assertEqual(err, "")
        self.assertNotIn("AD PROMPT MARKER", out + err)

        no_prompt_opener = FakeModelOpener()
        status, _out, _err, storage, _client_obj, document = self._run(no_prompt_opener, {})
        self.assertEqual(status, 0)
        self.assertEqual(no_prompt_opener.calls, [])
        self.assertEqual(storage.objects.get(base.REQUEST), None)
        self.assertEqual(document["ads"], {
            "outcome": "off", "failure": None, "breaks": [], "rejected": []})
        self.assertEqual(document["spelling"], {
            "requested": False, "replies": [], "failures": []})
        self.assertEqual(document["usage"], [])
        self.assertEqual(document["unansweredRequests"], 0)
        self.assertEqual(document["model"], "gemini-helium")

    def test_two_429_then_valid_ad_reply_yields_breaks(self) -> None:
        clock = FakeClock()
        sleep = FakeSleep(clock)
        opener = FakeModelOpener()
        opener.count_handler = lambda _info: (200, b'{"totalTokens":42}', {})
        responses = [
            (429, b"{}", {}),
            (429, b"{}", {}),
            (200, _body(REPLY_JSON, prompt=20, answer=7, thinking=1), {}),
        ]
        opener.generate_handler = lambda _info: responses.pop(0)
        status, out, err, storage, _client_obj, document = self._run(
            opener, {"adPromptHeader": AD_HEADER}, clock=clock, sleep=sleep)
        self.assertEqual(status, 0)
        self.assertTrue(document["ok"])
        self.assertEqual(sleep.waits, [2.0, 4.0])
        self.assertEqual(document["ads"]["outcome"], "checked")
        self.assertIsNone(document["ads"]["failure"])
        self.assertEqual(document["ads"]["breaks"], [{
            "kind": "sponsor", "label": "must-cut",
            "advertisers": ["Invented Sponsor"], "startCue": 0, "endCue": 0,
            "startSeconds": 0.0, "endSeconds": 5.0,
        }])
        self.assertEqual(document["ads"]["rejected"], [])
        self.assertEqual(document["spelling"], {
            "requested": False, "replies": [], "failures": []})
        self.assertEqual(document["usage"], [{
            "purpose": "ads", "promptTokens": 20, "answerTokens": 7,
            "thinkingTokens": 1,
        }])
        self.assertEqual(document["model"], "gemini-helium")
        self.assertEqual(set(opener.prompts("generate")),
                         {AD_HEADER + "#0 [0.00-5.00] spoken\n"})
        self.assertEqual(opener.prompts("count"), [
            gemini.ACCESS_TEXT, AD_HEADER + "#0 [0.00-5.00] spoken\n"])
        self.assertEqual(self._stages(storage), [
            "request", "downloading", "chapters", "transcribing",
            "finding-ads", "finishing"])
        self.assertEqual(out.count("cloud-prepare.failed"), 0)
        self.assertEqual(err, "")

    def test_blocked_truncated_and_non_json_ad_replies_mark_ads_may_remain(self) -> None:
        reply_cases = {
            "blocked": json.dumps({
                "promptFeedback": {"blockReason": "SAFETY"},
                "usageMetadata": {"promptTokenCount": 5, "candidatesTokenCount": 0,
                                  "thoughtsTokenCount": 1},
            }).encode(),
            "truncated": _body("partial", finish="MAX_TOKENS", prompt=5, answer=2,
                               thinking=1),
            "non-json reply": _body("I could not find any ads.", prompt=5, answer=9,
                                    thinking=0),
            "bad response json": b"{broken",
        }
        for name, body in reply_cases.items():
            with self.subTest(case=name):
                opener = FakeModelOpener()
                opener.count_handler = lambda _info: (200, b'{"totalTokens":10}', {})
                opener.generate_handler = lambda _info, value=body: (200, value, {})
                status, _out, _err, storage, _client_obj, document = self._run(
                    opener, {"adPromptHeader": AD_HEADER})
                self.assertEqual(status, 0)
                self.assertTrue(document["ok"])
                self.assertEqual(document["ads"]["outcome"], "failed")
                self.assertEqual(document["ads"]["failure"], "unusable-answer")
                self.assertEqual(document["ads"]["breaks"], [])
                self.assertEqual(document["ads"]["rejected"], [])
                self.assertEqual(len(opener.generate_calls), 1)
                self.assertEqual(len(document["usage"]), 1)
                self.assertEqual(document["usage"][0]["purpose"], "ads")
                if name == "blocked":
                    self.assertEqual(document["usage"][0]["promptTokens"], 5)
                self.assertIn("finishing", self._stages(storage))

    def test_one_failed_spelling_reply_is_recorded_and_requests_are_parallel(self) -> None:
        opener = FakeModelOpener()
        opener.count_handler = lambda _info: (200, b'{"totalTokens":20}', {})
        barrier = threading.Barrier(2, timeout=5)
        lock = threading.Lock()
        replies = [0]

        def generate(info):
            if not info["payload"]["contents"][0]["parts"][0]["text"].startswith(SPELL_HEADER):
                return 400, b"{}", {}
            barrier.wait()
            with lock:
                replies[0] += 1
                index = replies[0]
            if index == 1:
                return 403, b"{}", {}
            return 200, _body("RAW_SPELLING_REPLY", prompt=11, answer=3, thinking=1), {}

        opener.generate_handler = generate
        status, out, err, storage, _client_obj, document = self._run(
            opener, {"spellingPromptHeader": SPELL_HEADER})
        self.assertEqual(status, 0)
        self.assertTrue(document["ok"])
        self.assertEqual(document["ads"], {
            "outcome": "off", "failure": None, "breaks": [], "rejected": []})
        self.assertTrue(document["spelling"]["requested"])
        self.assertEqual(document["spelling"]["replies"].count("RAW_SPELLING_REPLY"), 1)
        self.assertEqual(document["spelling"]["replies"].count(None), 1)
        self.assertEqual(document["spelling"]["failures"].count("refused"), 1)
        self.assertEqual(document["spelling"]["failures"].count(None), 1)
        self.assertEqual(len(opener.generate_calls), 2)
        self.assertEqual(set(opener.prompts("generate")), {
            SPELL_HEADER + "1. spoken\n"})
        self.assertEqual(opener.prompts("count"), [
            gemini.ACCESS_TEXT, SPELL_HEADER + "1. spoken\n"])
        self.assertEqual(document["usage"], [{
            "purpose": "spelling", "promptTokens": 11,
            "answerTokens": 3, "thinkingTokens": 1,
        }])
        self.assertEqual(self._stages(storage), [
            "request", "downloading", "chapters", "transcribing",
            "spelling", "finishing"])
        self.assertNotIn("RAW_SPELLING_REPLY", out + err)

    def test_both_spelling_replies_are_stored_raw(self) -> None:
        opener = FakeModelOpener()
        opener.count_handler = lambda _info: (200, b'{"totalTokens":20}', {})
        barrier = threading.Barrier(2, timeout=5)
        lock = threading.Lock()
        replies = [0]

        def generate(_info):
            barrier.wait()
            with lock:
                replies[0] += 1
                index = replies[0]
            return 200, _body(f"reply-{index}", prompt=8, answer=2, thinking=0), {}

        opener.generate_handler = generate
        status, _out, _err, _storage, _client_obj, document = self._run(
            opener, {"spellingPromptHeader": SPELL_HEADER})
        self.assertEqual(status, 0)
        self.assertEqual(sorted(document["spelling"]["replies"]), ["reply-1", "reply-2"])
        self.assertEqual(document["spelling"]["failures"], [None, None])
        self.assertEqual(len(document["usage"]), 2)
        self.assertEqual([row["purpose"] for row in document["usage"]],
                         ["spelling", "spelling"])

    def test_only_allowed_prompts_are_sent_and_reply_never_requests_another_call(self) -> None:
        opener = FakeModelOpener()
        opener.count_handler = lambda _info: (200, b'{"totalTokens":10}', {})
        asking = "Please send me the audio file or an episode address to finish."
        opener.generate_handler = lambda _info: (200, _body(asking), {})
        status, out, err, _storage, _client_obj, document = self._run(
            opener, {"adPromptHeader": AD_HEADER})
        self.assertEqual(status, 0)
        self.assertEqual(document["ads"]["outcome"], "failed")
        self.assertEqual(document["ads"]["failure"], "unusable-answer")
        self.assertEqual(len(opener.generate_calls), 1)
        self.assertEqual(len(opener.count_calls), 2)
        self.assertEqual(len(opener.calls), 5)
        self.assertTrue(all("SPELL PROMPT MARKER" not in body.decode("utf-8", "replace")
                            for body in (call["body"] for call in opener.model_calls)))
        self.assertNotIn(asking, out + err)
        self.assertNotIn("fixture-token", out + err)
        self.assertNotIn("fixture-project", out + err)
        self.assertNotIn(asking, json.dumps(document))
        self.assertNotIn("fixture-token", json.dumps(document))
        self.assertNotIn("fixture-project", json.dumps(document))

        spell_opener = FakeModelOpener()
        spell_opener.count_handler = lambda _info: (200, b'{"totalTokens":10}', {})
        spell_opener.generate_handler = lambda _info: (
            200, _body("spelling raw", prompt=3, answer=1, thinking=0), {})
        status, _out, _err, storage, _client_obj, document = self._run(
            spell_opener, {"spellingPromptHeader": SPELL_HEADER})
        self.assertEqual(status, 0)
        self.assertEqual(document["ads"]["outcome"], "off")
        self.assertEqual(spell_opener.prompts("count"), [
            gemini.ACCESS_TEXT, SPELL_HEADER + "1. spoken\n"])
        self.assertEqual(len(spell_opener.generate_calls), 2)
        self.assertTrue(all(prompt.startswith(SPELL_HEADER)
                            for prompt in spell_opener.prompts("generate")))
        self.assertNotIn("finding-ads", self._stages(storage))

    def test_prompt_above_token_budget_is_not_sent_and_spelling_counted_once(self) -> None:
        opener = FakeModelOpener()

        def count(info):
            prompt = info["payload"]["contents"][0]["parts"][0]["text"]
            if prompt == gemini.ACCESS_TEXT:
                return 200, b'{"totalTokens":5}', {}
            if prompt.startswith(AD_HEADER):
                return 200, b'{"totalTokens":101}', {}
            return 200, b'{"totalTokens":80}', {}

        opener.count_handler = count
        opener.generate_handler = lambda _info: (
            200, _body("spell", prompt=4, answer=1, thinking=0), {})
        status, _out, _err, _storage, _client_obj, document = self._run(
            opener, {"adPromptHeader": AD_HEADER,
                     "spellingPromptHeader": SPELL_HEADER},
            token_budget=100)
        self.assertEqual(status, 0)
        self.assertEqual(document["ads"]["outcome"], "failed")
        self.assertEqual(document["ads"]["failure"], "prompt-too-large")
        self.assertEqual(len(opener.generate_calls), 2)
        self.assertTrue(all(prompt.startswith(SPELL_HEADER)
                            for prompt in opener.prompts("generate")))
        self.assertEqual(opener.prompts("count"), [
            gemini.ACCESS_TEXT, AD_HEADER + "#0 [0.00-5.00] spoken\n",
            SPELL_HEADER + "1. spoken\n"])
        self.assertEqual(document["spelling"]["replies"], ["spell", "spell"])
        self.assertEqual(document["spelling"]["failures"], [None, None])

    def test_cues_round_to_three_decimals_for_prompt_validation_and_result(self) -> None:
        opener = FakeModelOpener()
        opener.count_handler = lambda _info: (200, b'{"totalTokens":10}', {})
        opener.generate_handler = lambda _info: (200, _body(REPLY_JSON), {})
        status, _out, _err, _storage, _client_obj, document = self._run(
            opener, {"adPromptHeader": AD_HEADER}, audio_seconds=1.0,
            pcm_seconds=1.0, engine_factory=lambda _path: RawCueEngine())
        self.assertEqual(status, 0)
        self.assertEqual(document["cues"], [
            {"id": 0, "start": 0.123, "end": 0.988, "text": "rounded text"}])
        self.assertEqual(opener.generate_calls[0]["payload"]["contents"][0]["parts"][0]["text"],
                         AD_HEADER + "#0 [0.12-0.99] rounded text\n")
        self.assertEqual(document["ads"]["breaks"][0]["startSeconds"], 0.123)
        self.assertEqual(document["ads"]["breaks"][0]["endSeconds"], 0.988)

    def test_failed_run_after_model_access_carries_usage_and_unanswered(self) -> None:
        opener = FakeModelOpener()
        opener.count_handler = lambda _info: (200, b'{"totalTokens":5}', {})
        fetcher = base.FakeDownload(failure=FetchRejected("transport_failed"))
        status, _out, _err, _storage, _client_obj, document = self._run(
            opener, {"adPromptHeader": AD_HEADER}, fetcher=fetcher)
        self.assertEqual(status, 2)
        self.assertEqual(document["failure"], "transport_failed")
        self.assertEqual(document["usage"], [])
        self.assertEqual(document["unansweredRequests"], 0)
        self.assertEqual(fetcher.calls, [base.ADDRESS])
        self.assertEqual(len(opener.count_calls), 1)


class ParseOptionsTests(unittest.TestCase):
    def test_options_are_strict(self) -> None:
        valid = prepare_job.parse_prepare_request(json.dumps({
            "schema": 1, "enclosureAddress": base.ADDRESS, "audioSeconds": 5.0,
            "tokenBudget": 8192,
            "options": {"adPromptHeader": AD_HEADER,
                        "spellingPromptHeader": SPELL_HEADER,
                        "labellerPromptVersion": "v1"},
        }).encode())
        self.assertEqual(valid.options, {
            "adPromptHeader": AD_HEADER, "spellingPromptHeader": SPELL_HEADER,
            "labellerPromptVersion": "v1"})
        bad_options = [
            {"unknown": AD_HEADER},
            {"adPromptHeader": 3},
            {"adPromptHeader": None},
            {"adPromptHeader": "no suffix"},
            {"adPromptHeader": "x" * 32_768},
            {"spellingPromptHeader": "TRANSCRIPT:\n" + "x" * 32_768},
        ]
        for options in bad_options:
            with self.subTest(options=list(options)):
                raw = json.dumps({
                    "schema": 1, "enclosureAddress": base.ADDRESS, "audioSeconds": 5.0,
                    "tokenBudget": 8192, "options": options,
                }).encode()
                with self.assertRaisesRegex(prepare_job.JobRejected, "request_invalid"):
                    prepare_job.parse_prepare_request(raw)


if __name__ == "__main__":
    unittest.main(verbosity=2)
