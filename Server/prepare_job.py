"""Unattended preparation job: claim, download, transcribe, and record."""

from __future__ import annotations

import contextlib
import io
import json
import math
import multiprocessing
import os
import re
import signal
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Callable, Iterator, Mapping, Sequence

from Server import chapters, ffmpeg, gemini, media_shims, prepare_render, transcribe_job
from Server.audio import AudioRejected
from Server.enclosure_fetch import EnclosureFetcher
from Server.public_fetch import FetchRejected
from Server.runtime import RuntimeRejected
from Server.speech import OfflineSpeechEngine, SAMPLE_RATE
from Server.transcribe_job import (
    MAX_AUDIO_SECONDS, JobRejected, ObjectExists,
    TransportError, validated_cues,
)


OUTPUT_SCHEMA = 1
MAX_REQUEST_BYTES = 512 * 1024
MAX_RESULT_BYTES = 16 * 1024 * 1024
MAX_CHILD_BYTES = 16 * 1024 * 1024
MAX_TOKEN_BUDGET = 10_000_000
MAX_HEADER_CHARACTERS = 32_768
MAX_TITLE_CHARACTERS = 4_096
MAX_NOTES_CHARACTERS = 32_768
AUDIO_LENGTH_TOLERANCE = 0.05
JOB_DOWNLOAD_AND_AI_RESERVE_S = 1200.0
JOB_RENDER_BASE_S = 300.0
JOB_RENDER_AUDIO_DIVISOR = 10.0
JOB_OVERHEAD_RESERVE_S = 180.0
_OPTION_HEADERS = ("adPromptHeader", "spellingPromptHeader")
_OPTION_KEYS = frozenset({
    "adPromptHeader", "spellingPromptHeader", "labellerPromptVersion",
    "removeSelfPromotion", "evenOutVoiceLoudness", "episodeTitle", "episodeNotes",
})
_HEADER_SUFFIX = "TRANSCRIPT:\n"
_REQUEST_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z")
_EXECUTION = re.compile(r"[a-z][a-z0-9-]{0,62}\Z")
_FAILURE_CODE = re.compile(r"[a-z][a-z0-9_-]{0,63}\Z")
_PROMPT_VERSION = re.compile(r"[a-z0-9-]{1,64}\Z")
_BUCKET = re.compile(r"[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]\Z")
_IMAGE_DIGEST = re.compile(r"sha256:[0-9a-f]{64}\Z")


@dataclass(frozen=True, slots=True)
class PrepareRequest:
    enclosure_address: str
    audio_seconds: float
    token_budget: int
    options: dict


def _unique_object(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result: dict[str, object] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key")
        result[key] = value
    return result


def _reject_constant(_value: str) -> object:
    raise ValueError("invalid constant")


def _encode(document: Mapping[str, object]) -> bytes:
    return json.dumps(document, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False, allow_nan=False).encode("utf-8")


def parse_prepare_request(raw: bytes) -> PrepareRequest:
    """Validate the stored request document before any network or decode."""
    try:
        document = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique_object,
                              parse_constant=_reject_constant)
    except (UnicodeError, ValueError, TypeError, RecursionError):
        raise JobRejected("request_invalid") from None
    if type(document) is not dict:
        raise JobRejected("request_invalid")
    if set(document) != {"schema", "enclosureAddress", "audioSeconds", "tokenBudget", "options"}:
        raise JobRejected("request_invalid")
    if type(document["schema"]) is not int or document["schema"] != 1:
        raise JobRejected("request_invalid")
    address = document["enclosureAddress"]
    if (not isinstance(address, str) or not address or len(address) > 4096
            or any(ord(character) <= 0x20 or ord(character) >= 0x7f for character in address)):
        raise JobRejected("request_invalid")
    audio_seconds = document["audioSeconds"]
    if (type(audio_seconds) not in (int, float) or not math.isfinite(audio_seconds)
            or not 0 < audio_seconds <= MAX_AUDIO_SECONDS):
        raise JobRejected("request_invalid")
    token_budget = document["tokenBudget"]
    if type(token_budget) is not int or not 0 < token_budget <= MAX_TOKEN_BUDGET:
        raise JobRejected("request_invalid")
    options = document["options"]
    if type(options) is not dict or any(key not in _OPTION_KEYS for key in options):
        raise JobRejected("request_invalid")
    for key in _OPTION_HEADERS:
        if key in options:
            value = options[key]
            if (type(value) is not str or len(value) > MAX_HEADER_CHARACTERS
                    or not value.endswith(_HEADER_SUFFIX)):
                raise JobRejected("request_invalid")
    if "adPromptHeader" in options:
        version = options.get("labellerPromptVersion")
        if type(version) is not str or not _PROMPT_VERSION.fullmatch(version):
            raise JobRejected("request_invalid")
    elif "labellerPromptVersion" in options:
        raise JobRejected("request_invalid")
    for key in ("removeSelfPromotion", "evenOutVoiceLoudness"):
        if key in options and type(options[key]) is not bool:
            raise JobRejected("request_invalid")
    for key, limit in (("episodeTitle", MAX_TITLE_CHARACTERS),
                       ("episodeNotes", MAX_NOTES_CHARACTERS)):
        if key in options:
            value = options[key]
            if type(value) is not str or len(value) > limit:
                raise JobRejected("request_invalid")
    return PrepareRequest(address, float(audio_seconds), token_budget, dict(options))


class PrepObjects:
    """Only the four request-scoped bucket names this job may touch."""

    def __init__(self, transport: transcribe_job.Transport, bucket: str, request_id: str) -> None:
        self._transport = transport
        self._bucket = bucket
        self.request_id = request_id
        self.request_name = f"req/{request_id}.json"
        self.claim_name = f"prep/{request_id}/claim"
        self.status_name = f"prep/{request_id}/status.json"
        self.result_name = f"prep/{request_id}/result.json"

    def create_claim(self, execution: str) -> bool:
        owner = execution.encode("ascii")
        try:
            self._transport.create(self._bucket, self.claim_name, owner,
                                   "text/plain; charset=utf-8")
        except ObjectExists:
            # A lost reply makes the retry find this run's own claim.
            return self._read_claim() == owner
        return True

    def _read_claim(self) -> bytes:
        size, generation = self._transport.stat(self._bucket, self.claim_name)
        if not 0 < size <= 64:
            return b""
        return self._transport.read_range(self._bucket, self.claim_name, generation, 0, size)

    def read_request(self) -> bytes:
        try:
            size, generation = self._transport.stat(self._bucket, self.request_name)
        except TransportError as error:
            if str(error) == "http_404":
                raise JobRejected("request_missing") from None
            raise JobRejected("request_unreadable") from None
        if type(size) is not int or size <= 0 or size > MAX_REQUEST_BYTES:
            raise JobRejected("request_size_invalid")
        buffer = io.BytesIO()
        try:
            self._transport.stream_read(self._bucket, self.request_name, generation, size, buffer)
        except TransportError as error:
            if str(error) == "http_404":
                raise JobRejected("request_missing") from None
            raise JobRejected("request_unreadable") from None
        return buffer.getvalue()

    def delete_request(self) -> None:
        try:
            self._transport.delete(self._bucket, self.request_name)
        except TransportError:
            raise JobRejected("request_delete_failed") from None

    def write_status(self, stage: str) -> None:
        # The stage name is only shown to the owner, so losing one never stops a run.
        with contextlib.suppress(TransportError):
            self._transport.write(
                self._bucket, self.status_name,
                _encode({"stage": stage}), "application/json")

    def write_result(self, document: Mapping[str, object]) -> None:
        encoded = _encode(document)
        if len(encoded) > MAX_RESULT_BYTES:
            raise JobRejected("result_too_large")
        try:
            # Create-only: a finished result is never replaced, for example by the
            # failure written after the reply to the first write was lost.
            self._transport.create(
                self._bucket, self.result_name, encoded, "application/json")
        except ObjectExists:
            return
        except TransportError:
            raise JobRejected("result_write_failed") from None

    def publish_ready(self, path: Path, byte_count: int) -> None:
        prepare_render.publish_ready(
            self._transport, self._bucket, self.request_id, path, byte_count)


_FAILURE_TYPES = (
    JobRejected, FetchRejected, TransportError, RuntimeRejected,
    ffmpeg.FFmpegRejected, AudioRejected, prepare_render.RenderRejected,
)


def _failure_code(error: object, fallback: str = "prepare_failed") -> str:
    """Map only Wilted's own fixed-code errors to a stored failure identifier."""
    if isinstance(error, _FAILURE_TYPES):
        value = str(error)
        if _FAILURE_CODE.fullmatch(value):
            return value
    return fallback


def _execution_name(env: Mapping[str, str]) -> str:
    execution = env.get("CLOUD_RUN_EXECUTION") or env.get("WILTED_EXECUTION") or ""
    if (not isinstance(execution, str) or execution == "discarded"
            or not _EXECUTION.fullmatch(execution)):
        raise JobRejected("execution_invalid")
    return execution


def _parse_arguments(argv: Sequence[str]) -> str:
    if len(argv) != 2 or argv[0] != "prepare" or not _REQUEST_ID.fullmatch(argv[1]):
        raise JobRejected("usage_invalid")
    return argv[1]


def _transcription_limit(audio_seconds: float) -> float:
    return max(600.0, audio_seconds / 3.0 + 300.0)


def job_envelope_seconds(reserved_audio_seconds: float) -> int:
    """Whole-job run limit matching the worker and Mac reservation formula."""
    transcription = _transcription_limit(reserved_audio_seconds)
    return int(math.ceil(
        transcription + JOB_DOWNLOAD_AND_AI_RESERVE_S
        + JOB_RENDER_BASE_S + reserved_audio_seconds / JOB_RENDER_AUDIO_DIVISOR
    ))


def render_timeout_seconds(
    *,
    reserved_audio_seconds: float,
    measured_audio_seconds: float,
    transcription_elapsed_seconds: float,
    job_elapsed_seconds: float,
) -> float:
    """Reallocate bounded unused transcription time to rendering within the job envelope."""
    reserved = float(reserved_audio_seconds)
    measured = min(max(0.0, float(measured_audio_seconds)), reserved)
    transcription_limit = _transcription_limit(reserved)
    base_render = JOB_RENDER_BASE_S + measured / JOB_RENDER_AUDIO_DIVISOR
    unused_transcription = max(
        0.0, transcription_limit - max(0.0, float(transcription_elapsed_seconds))
    )
    target = base_render + min(measured / JOB_RENDER_AUDIO_DIVISOR, unused_transcription)
    remaining = (
        job_envelope_seconds(reserved)
        - max(0.0, float(job_elapsed_seconds))
        - JOB_OVERHEAD_RESERVE_S
    )
    if remaining <= 0.0:
        raise prepare_render.RenderRejected("render_timeout")
    return min(target, remaining)


def _stop_process(process: multiprocessing.Process) -> None:
    """End the child and the ffmpeg it started, which share a process group."""
    with contextlib.suppress(Exception):
        if process.is_alive():
            _signal_group(process, signal.SIGTERM)
            process.join(timeout=2.0)
        # ffmpeg can outlive its parent, so the group is always cleared.
        _signal_group(process, signal.SIGKILL)
        process.join(timeout=2.0)


def _signal_group(process: multiprocessing.Process, number: int) -> None:
    try:
        os.killpg(process.pid, number)
    except ProcessLookupError:
        # No group yet: the child is still starting, or everything has ended.
        if process.is_alive():
            os.kill(process.pid, number)


def _probe_length(source: Path) -> float:
    """The length the worker will measure for ``source``, which ad breaks are checked against."""
    try:
        seconds = media_shims.measure_duration(source)
    except (media_shims.ShimRejected, ffmpeg.FFmpegRejected, OSError):
        raise JobRejected("duration_unreadable") from None
    if not math.isfinite(seconds) or seconds <= 0:
        raise JobRejected("duration_unreadable")
    return seconds


def _exit_on_stop(_number: int, _frame: object) -> None:
    """Unwind through the ``finally`` blocks, which stop the children; write no result."""
    # A second signal must not interrupt that cleanup.
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    raise SystemExit(128 + signal.SIGTERM)


def _transcribe_in_child(source: Path, model_dir: Path, audio_seconds: float,
                         engine_factory: Callable[[Path], OfflineSpeechEngine],
                         timeout: float) -> dict[str, object]:
    """Run recognition in a forked child so its model memory is released on exit."""
    context = multiprocessing.get_context("fork")
    receive, send = context.Pipe(duplex=False)
    process = context.Process(
        target=_transcription_child,
        args=(send, str(source), str(model_dir), audio_seconds, engine_factory),
        name="wilted-prepare-transcribe")
    process.start()
    send.close()
    try:
        if not receive.poll(timeout):
            _stop_process(process)
            raise JobRejected("transcription_timeout")
        try:
            payload = receive.recv_bytes(MAX_CHILD_BYTES)
        except (EOFError, OSError):
            raise JobRejected("transcription_failed") from None
        process.join(timeout=5.0)
        if process.is_alive():
            _stop_process(process)
            raise JobRejected("transcription_failed")
        if process.exitcode != 0:
            raise JobRejected("transcription_failed")
    finally:
        try:
            receive.close()
        except Exception:
            pass
        _stop_process(process)
    try:
        message = json.loads(payload.decode("utf-8"))
    except (UnicodeError, ValueError):
        raise JobRejected("transcription_failed") from None
    if type(message) is not dict:
        raise JobRejected("transcription_failed")
    if message.get("ok") is not True:
        failure = message.get("failure")
        if isinstance(failure, str) and _FAILURE_CODE.fullmatch(failure):
            raise JobRejected(failure)
        raise JobRejected("transcription_failed")
    return message


def _transcription_child(connection, source: str, model_dir: str, audio_seconds: float,
                         engine_factory: Callable[[Path], OfflineSpeechEngine]) -> None:
    # The parent's stop handler must not run here: a stop should simply end this process.
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    try:
        os.setpgid(0, 0)
        try:
            descriptor = os.open(os.devnull, os.O_WRONLY)
            os.dup2(descriptor, 1)
            os.dup2(descriptor, 2)
            os.close(descriptor)
        except OSError:
            pass
        engine = engine_factory(Path(model_dir))
        path = Path(source)

        def limited_windows() -> Iterator[tuple[int, bytes]]:
            for offset, pcm in ffmpeg.iter_pcm_windows(path, media_type="audio/mpeg"):
                if not isinstance(pcm, bytes) or len(pcm) % 2:
                    raise JobRejected("transcription_failed")
                if (offset + len(pcm) // 2) / SAMPLE_RATE > audio_seconds + AUDIO_LENGTH_TOLERANCE:
                    raise JobRejected("longer-than-stated")
                yield offset, pcm

        transcript = engine.transcribe_windows(limited_windows())
        duration = float(transcript.duration)
        if not math.isfinite(duration) or duration <= 0:
            raise JobRejected("transcription_failed")
        if duration > audio_seconds + AUDIO_LENGTH_TOLERANCE:
            raise JobRejected("longer-than-stated")
        payload = {
            "ok": True,
            "durationSeconds": duration,
            "cues": validated_cues(transcript, duration),
            "modelHashes": dict(sorted(transcript.model_hashes.items())),
        }
        connection.send_bytes(_encode(payload))
    except BaseException as error:
        try:
            connection.send_bytes(_encode({
                "ok": False,
                "failure": _failure_code(error, fallback="transcription_failed"),
            }))
        except Exception:
            pass
    finally:
        try:
            connection.close()
        except Exception:
            pass


def _pause_model(model: gemini.GeminiClient) -> None:
    pause = getattr(model, "pause_budget", None)
    if callable(pause):
        pause()


def _failed_document(model: gemini.GeminiClient, code: str) -> dict[str, object]:
    document: dict[str, object] = {"schema": OUTPUT_SCHEMA, "ok": False, "failure": code}
    if getattr(model, "requested", False):
        document["usage"] = list(getattr(model, "usage", []))
        document["unansweredRequests"] = int(getattr(model, "unanswered_requests", 0))
    return document


def _prepare_owned(objects: PrepObjects, env: Mapping[str, str], image_digest: str,
                   execution: str, fetcher: EnclosureFetcher | None,
                   engine_factory: Callable[[Path], OfflineSpeechEngine],
                   clock: Callable[[], float], report: Callable[[str], None],
                   transcription_limit: float | None,
                   model: gemini.GeminiClient, job_started: float) -> dict[str, object]:
    objects.write_status("request")
    raw = objects.read_request()
    objects.delete_request()
    request = parse_prepare_request(raw)
    ad_header = request.options.get("adPromptHeader")
    spelling_header = request.options.get("spellingPromptHeader")
    if ad_header is not None or spelling_header is not None:
        try:
            model.check_access()
        except gemini.GeminiRejected as error:
            if error.code == "ai-unavailable":
                raise JobRejected("ai-unavailable") from None
        finally:
            _pause_model(model)
    objects.write_status("downloading")
    downloader = fetcher if fetcher is not None else EnclosureFetcher(clock=clock)
    with tempfile.TemporaryDirectory(
            prefix="wilted-prepare-", dir=env.get("TMPDIR") or None) as temporary:
        source = Path(temporary) / "source.mp3"
        fetched = downloader.fetch(request.enclosure_address, source)
        probed = _probe_length(source)
        objects.write_status("chapters")
        marks = chapters.read_embedded_id3_chapters(source)
        chapter_rows = [] if marks is None else [
            {"startSeconds": mark.start_seconds, "title": mark.title} for mark in marks
        ]
        objects.write_status("transcribing")
        transcribe_started = clock()
        transcript = _transcribe_in_child(
            source, Path(env.get("WILTED_MODEL_DIR", "/model")), request.audio_seconds,
            engine_factory, transcription_limit or _transcription_limit(request.audio_seconds))
        transcribe_elapsed = max(0.0, clock() - transcribe_started)
        # The piped decode can read a few ms past the file; the worker measures the file.
        duration = min(float(transcript["durationSeconds"]), probed)
        labelled = prepare_render.labeller_transcript(transcript["cues"], duration)
        cues = labelled.cues
        model_result = gemini.analyze_episode(
            model, cues, duration, request.token_budget,
            ad_header=ad_header, spelling_header=spelling_header,
            stage=objects.write_status)
        objects.write_status("finishing")
        render_limit = render_timeout_seconds(
            reserved_audio_seconds=request.audio_seconds,
            measured_audio_seconds=duration,
            transcription_elapsed_seconds=transcribe_elapsed,
            job_elapsed_seconds=max(0.0, clock() - job_started),
        )
        rendered = prepare_render.render_worker(
            source=source, source_sha256=fetched.sha256,
            source_byte_count=fetched.byte_count, audio_seconds=duration,
            options=request.options, ads=model_result["ads"], transcript=labelled,
            execution=execution, image_digest=image_digest, env=env,
            work_root=Path(temporary), timeout_seconds=render_limit)
        objects.publish_ready(rendered.path, rendered.byte_count)
        document: dict[str, object] = {
            "schema": OUTPUT_SCHEMA,
            "ok": True,
            "requestID": objects.request_id,
            "sourceSHA256": fetched.sha256,
            "byteCount": fetched.byte_count,
            "audioSeconds": duration,
            "cues": cues,
            "cueDigest": labelled.digest,
            "chapters": chapter_rows,
            "modelHashes": transcript["modelHashes"],
            "imageDigest": image_digest or None,
            "ads": model_result["ads"],
            "spelling": model_result["spelling"],
            "usage": list(getattr(model, "usage", [])),
            "unansweredRequests": int(getattr(model, "unanswered_requests", 0)),
            "model": gemini.MODEL,
            "worker": rendered.worker,
            "output": {
                "sha256": rendered.sha256,
                "byteCount": rendered.byte_count,
                "changed": rendered.changed,
            },
        }
        objects.write_result(document)
    report(f"cloud-prepare.done cues={len(document['cues'])}")
    return document


def run(argv: Sequence[str], env: Mapping[str, str], *,
        transport: transcribe_job.Transport | None = None,
        fetcher: EnclosureFetcher | None = None,
        engine_factory: Callable[[Path], OfflineSpeechEngine] = OfflineSpeechEngine,
        clock: Callable[[], float] = time.monotonic,
        report: Callable[[str], None] = lambda line: print(line, flush=True),
        transcription_limit_seconds: float | None = None,
        sleep: Callable[[float], None] | None = None,
        gemini_client: gemini.GeminiClient | None = None) -> dict[str, object] | None:
    """Claim and execute one prepare request; ``None`` means another run claimed it."""
    job_started = clock()
    request_id = _parse_arguments(argv)
    bucket = env.get("WILTED_TRANSCRIBE_BUCKET", "")
    if not _BUCKET.match(bucket):
        raise JobRejected("bucket_invalid")
    execution = _execution_name(env)
    image_digest = env.get("WILTED_IMAGE_DIGEST", "")
    if image_digest and not _IMAGE_DIGEST.match(image_digest):
        raise JobRejected("image_digest_invalid")
    storage = transport if transport is not None else prepare_render.PrepareTransport()
    objects = PrepObjects(storage, bucket, request_id)
    try:
        claimed = objects.create_claim(execution)
    except TransportError:
        raise JobRejected("claim_failed") from None
    if not claimed:
        return None
    model = gemini_client if gemini_client is not None else gemini.GeminiClient(
        clock=clock, sleep=sleep if sleep is not None else time.sleep)
    report("cloud-prepare.claimed")
    try:
        return _prepare_owned(objects, env, image_digest, execution, fetcher, engine_factory,
                              clock, report, transcription_limit_seconds, model, job_started)
    except Exception as error:
        code = _failure_code(error, fallback="prepare_failed")
        document = _failed_document(model, code)
        try:
            objects.write_result(document)
        except Exception:
            report("cloud-prepare.result-write-failed")
        report(f"cloud-prepare.failed failure={code}")
        return document


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None, **options) -> int:
    """Run ``prepare <id>`` or a legacy ``transcribe_job`` request."""
    arguments = list(sys.argv[1:] if argv is None else argv)
    environment = os.environ if env is None else env
    if arguments[:1] == ["prepare"]:
        # As PID 1 in the job, an unhandled SIGTERM would be ignored outright.
        previous = signal.signal(signal.SIGTERM, _exit_on_stop)
        try:
            document = run(arguments, environment, **options)
        except Exception as error:
            print(f"error: {_failure_code(error)}", flush=True)
            return 2
        finally:
            signal.signal(signal.SIGTERM, previous)
        if document is None:
            return 0
        if document.get("ok") is True:
            return 0
        failure = document.get("failure")
        if isinstance(failure, str) and _FAILURE_CODE.fullmatch(failure):
            print(f"error: {failure}", flush=True)
        else:
            print("error: prepare_failed", flush=True)
        return 2
    sanitized = dict(environment)
    sanitized.pop("WILTED_GCS_ENDPOINT", None)
    sanitized.pop("WILTED_METADATA_ENDPOINT", None)
    legacy_options = {
        key: options[key]
        for key in ("transport", "engine_factory", "clock", "report")
        if key in options
    }
    return transcribe_job.main(arguments, sanitized, **legacy_options)


if __name__ == "__main__":
    raise SystemExit(main())
