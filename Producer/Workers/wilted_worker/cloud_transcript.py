"""The cloud transcript source: Parakeet run as one Cloud Run job per episode.

Contract with ``Server/transcribe_job.py``: upload ``in/<id>.raw`` (16 kHz mono s16le PCM), run
the job with ``<id> <sha256> <bytes> <seconds>``, read ``out/<id>.json``, all through the owner's
``gcloud`` login. Segments are saved per source hash, model and image digest: the first stage
may run the job, the cut stage only reads (``cloud-transcript-missing`` without it). Nothing
here runs local speech-to-text or falls back to another mode. Typed reasons: ``cloud-auth``,
``cloud-image-changed``, ``cloud-job-failed``, ``cloud-timeout``, ``cloud-result-invalid``,
``cloud-too-long``, ``cloud-store-unavailable``.
"""
from __future__ import annotations

import contextlib
import hashlib
import json
import math
import os
import re
import shutil
import stat
import subprocess
import tempfile
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from . import reporting as _worker_reporting
from .constants import (
    ALIGNED_STT_CLOUD_MODEL,
    ALIGNED_TIMING_TAIL_ALLOWANCE_S,
    CLOUD_MAX_AUDIO_SECONDS,
    CLOUD_MODEL_HASHES,
    CLOUD_STORE_MAX_BYTES,
    CLOUD_STORE_RETENTION_S,
    CLOUD_TASK_TIMEOUT_CAP_S,
    CLOUD_TASK_TIMEOUT_FLOOR_S,
    CLOUD_USD_PER_EXECUTION_SECOND,
    SWIFT_CUE_TEXT_MAX_UTF8_BYTES,
    SWIFT_TRANSCRIPT_CUES_MAX_ENCODED_BYTES,
    SWIFT_TRANSCRIPT_MAX_CUE_COUNT,
    SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES,
)
from .cue_timing import CachedAlignedSegment
from .reporting import WorkerError

STORE_SCHEMA = 1
RESULT_SCHEMA = 1
BYTES_PER_SECOND = 32_000
MAX_RESULT_BYTES = 16 * 1024 * 1024
POLL_SECONDS = 15.0
DECODE_TIMEOUT_S, TRANSFER_TIMEOUT_S, CALL_TIMEOUT_S, CANCEL_TIMEOUT_S = 1800.0, 3600.0, 60.0, 30.0
EXECUTION_GRACE_S, MAX_POLL_FAILURES, HEARTBEAT_S = 300.0, 3, 15.0
# A `.cloud-*.tmp` save temporary older than this is left by a save that died; a fresh
# one belongs to a save still running and is never touched.
CLOUD_STORE_TEMP_STALE_S = 24 * 60 * 60
_TEMP_PREFIX, _TEMP_SUFFIX = ".cloud-", ".tmp"
_STORE_OPEN_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW

_PROJECT = re.compile(r"[a-z][a-z0-9:.-]{4,60}\Z")
_NAME = re.compile(r"[a-z][a-z0-9-]{0,62}\Z")
_BUCKET = re.compile(r"[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]\Z")
_DIGEST = re.compile(r"sha256:[0-9a-f]{64}\Z")
_IMAGE_DIGEST = re.compile(r"@(sha256:[0-9a-f]{64})\Z")
_RECORD_NAME = re.compile(r"[0-9a-f]{64}\.json")
_TIME = re.compile(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.(\d+))?Z\Z")
_AUTH = re.compile(
    r"reauthenticat|gcloud auth|active account|unauthenticated|invalid_grant|"
    r"permission[_ ]denied|does not have .{0,60}permission|\bHTTPError 40[13]\b", re.IGNORECASE)
_MISSING = re.compile(r"matched no objects|not found|\b404\b", re.IGNORECASE)
_DEADLINE = re.compile(r"deadline|timed out|timeout", re.IGNORECASE)
# A result that failed these checks can never be saved, so it is deleted rather than kept.
UNUSABLE_RESULT_CODES = ("cloud-result-invalid", "cloud-image-changed")

_sleep = time.sleep
_monotonic = time.monotonic
_clock = time.time

_fail = WorkerError

@dataclass(frozen=True)
class CloudConfig:
    """The owner-created resources and the admitted image, from ``request['cloudTranscript']``."""

    bucket: str
    job: str
    region: str
    image_digest: str
    store_directory: Path
    project: str | None = None
    gcloud: str | None = None
    poll_seconds: float = POLL_SECONDS
    max_wait_seconds: float | None = None

    @classmethod
    def from_request(cls, request: dict) -> CloudConfig:
        raw = request.get("cloudTranscript")
        if not isinstance(raw, dict):
            raise _fail("invalid-request", "cloud transcription requires cloudTranscript")

        def field(key: str, pattern: re.Pattern | None = None, *, optional: bool = False, low=0.0, high=0.0):
            """One validated field: a pattern-checked string, an absolute path, or a bounded number."""
            value = raw.get(key)
            if value is None and optional:
                return None
            ok = (isinstance(value, str) and bool(pattern.match(value)) if pattern is not None
                  else type(value) in (int, float) and low <= value <= high if high
                  else isinstance(value, str) and os.path.isabs(value))
            if not ok:
                raise _fail("invalid-request", f"cloudTranscript.{key} is missing or invalid")
            return value

        return cls(
            bucket=field("bucket", _BUCKET), job=field("job", _NAME), region=field("region", _NAME),
            image_digest=field("imageDigest", _DIGEST), store_directory=Path(field("storeDirectory")),
            project=field("project", _PROJECT, optional=True), gcloud=field("gcloud", optional=True),
            poll_seconds=field("pollSeconds", optional=True, low=0.01, high=60.0) or POLL_SECONDS,
            max_wait_seconds=field("maxWaitSeconds", optional=True, low=0.01,
                                   high=CLOUD_TASK_TIMEOUT_CAP_S + EXECUTION_GRACE_S))

def task_timeout_seconds(duration: float) -> int:
    """The Cloud Run task timeout for ``duration`` seconds of audio."""
    return int(min(CLOUD_TASK_TIMEOUT_CAP_S, max(CLOUD_TASK_TIMEOUT_FLOOR_S, math.ceil(duration / 3 + 300))))

def _bounded(command: list[str], *, timeout: float, stage: str, failure: str,
             env: dict | None = None, heartbeat: float = HEARTBEAT_S,
             input_text: str | None = None) -> str:
    """Run one child with a hard bound. It stays in this process group and never outlives us."""
    try:
        process = subprocess.Popen(
            command, stdin=subprocess.PIPE if input_text is not None else subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    except OSError as error:
        raise _fail(failure, f"cannot start {Path(command[0]).name}: {error}") from error
    started = _monotonic()
    pending = input_text.encode("utf-8") if input_text is not None else None
    try:
        while True:
            try:
                stdout, stderr = process.communicate(
                    input=pending, timeout=min(heartbeat, max(0.01, timeout - (_monotonic() - started))))
                break
            except subprocess.TimeoutExpired:
                pending = None
                elapsed = _monotonic() - started
                if elapsed >= timeout:
                    raise _fail(failure if failure == "audio-decode-failed" else "cloud-timeout",
                                f"{Path(command[0]).name} exceeded its {timeout:.0f}s limit") from None
                _worker_reporting.progress(stage, f"{Path(command[0]).name} running for {elapsed:.0f}s")
    finally:
        if process.poll() is None:
            process.kill()
            with contextlib.suppress(Exception):
                process.communicate(timeout=5)
    if process.returncode != 0:
        message = stderr.decode("utf-8", "replace")
        tail = " ".join(message.split())[-300:]
        if _AUTH.search(message):
            raise _fail("cloud-auth", f"gcloud is not signed in or not allowed: {tail}")
        raise _fail(failure, f"{Path(command[0]).name} exited {process.returncode}: {tail}")
    try:
        return stdout.decode("utf-8")
    except UnicodeDecodeError:
        raise _fail("cloud-result-invalid", f"{Path(command[0]).name} returned text that is not UTF-8") from None

class _Gcloud:
    def __init__(self, config: CloudConfig) -> None:
        self.config = config
        path = config.gcloud or shutil.which("gcloud")
        self.path = path if path and os.access(path, os.X_OK) else None
        self.env = {**os.environ, "CLOUDSDK_CORE_DISABLE_PROMPTS": "1"}

    def run(self, args: list[str], *, timeout: float, stage: str, failure: str,
            input_text: str | None = None) -> str:
        if not self.path:
            raise _fail("cloud-auth", "gcloud is not installed")
        project = ["--project", self.config.project] if self.config.project else []
        return _bounded([self.path, *args, *project], timeout=timeout, stage=stage, failure=failure,
                        env=self.env, input_text=input_text)

    def uri(self, prefix: str, request_id: str) -> str:
        return f"gs://{self.config.bucket}/{prefix}/{request_id}.{'raw' if prefix == 'in' else 'json'}"

def _require_storable(segments: list[CachedAlignedSegment], total: float | None) -> None:
    """Swift cue limits and audio fit; a cue Swift cannot store would leave a hole."""
    bad = lambda detail: _fail("cloud-result-invalid", f"cloud transcript {detail}")  # noqa: E731
    if not segments or len(segments) > SWIFT_TRANSCRIPT_MAX_CUE_COUNT:
        raise bad("has no cues or too many cues")
    encoded, text_bytes, previous = 2, 0, 0.0
    for segment in segments:
        size = len(segment.text.encode("utf-8"))
        if size > SWIFT_CUE_TEXT_MAX_UTF8_BYTES:
            raise bad("has a cue longer than Swift stores")
        text_bytes += size + 1
        encoded += size + segment.text.count("/") + segment.text.count('"') + 70
        if not (0 <= segment.start_s < segment.end_s < math.inf) or segment.start_s < previous:
            raise bad("has unordered or untimed cues")
        previous = segment.start_s
        if total is not None and (segment.start_s >= total or segment.end_s > total + ALIGNED_TIMING_TAIL_ALLOWANCE_S):
            raise bad("does not fit the audio")
    if text_bytes > SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES or encoded > SWIFT_TRANSCRIPT_CUES_MAX_ENCODED_BYTES:
        raise bad("is larger than Swift stores")

def _remove_file(directory: int, name: str) -> bool:
    """Unlink one owned store file; true only when it went, so the budget stays honest."""
    try:
        os.unlink(name, dir_fd=directory)
    except OSError:
        return False
    return True

class TranscriptStore:
    """Durable segments per source hash + model + image digest, 30 days, size bounded."""

    def __init__(self, directory: Path) -> None:
        self.directory = directory

    def _path(self, source_hash: str, digest: str) -> Path:
        key = f"{STORE_SCHEMA}\0{source_hash}\0{ALIGNED_STT_CLOUD_MODEL}\0{digest}"
        return self.directory / f"{hashlib.sha256(key.encode()).hexdigest()}.json"

    @staticmethod
    def _read_record(directory: int, name: str) -> dict:
        """Refuse links or special files at the actual open."""
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        with os.fdopen(fd, "r", encoding="utf-8") as handle:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("not a regular transcript")
            return json.load(handle)

    def load(self, source_hash: str, digest: str) -> list[CachedAlignedSegment] | None:
        name = self._path(source_hash, digest).name
        directory = None
        try:
            directory = os.open(self.directory, _STORE_OPEN_FLAGS)
            record = self._read_record(directory, name)
            if (record["schema"] != STORE_SCHEMA or record["sourceHash"] != source_hash
                    or record["model"] != ALIGNED_STT_CLOUD_MODEL or record["imageDigest"] != digest
                    or _clock() - float(record["savedAt"]) > CLOUD_STORE_RETENTION_S):
                raise ValueError("record does not match its key or is expired")
            segments = _segments_from_rows(record["segments"])
            _require_storable(segments, None)
            return segments
        except FileNotFoundError:
            return None  # a missing record is a cache miss
        except OSError as error:
            # A transient read must never drop a valid record nor admit a paid retry.
            raise _fail("cloud-store-unavailable",
                        "the saved cloud transcript could not be read") from error
        except (ValueError, KeyError, TypeError, WorkerError):
            if directory is not None:
                _remove_file(directory, name)
            _worker_reporting.progress("cloud.store.invalid", "discarded an unusable saved cloud transcript")
            return None
        finally:
            if directory is not None:
                os.close(directory)

    def save(self, source_hash: str, digest: str, segments: list[CachedAlignedSegment], execution: dict) -> None:
        record = {
            "schema": STORE_SCHEMA, "sourceHash": source_hash, "model": ALIGNED_STT_CLOUD_MODEL,
            "imageDigest": digest, "savedAt": _clock(), "execution": execution,
            "segments": [{"text": s.text, "start_s": s.start_s, "end_s": s.end_s} for s in segments],
        }
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        temporary = f"{_TEMP_PREFIX}{uuid.uuid4().hex}{_TEMP_SUFFIX}"
        directory = os.open(self.directory, _STORE_OPEN_FLAGS)
        try:
            descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=directory)
            try:
                with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                    json.dump(record, handle, separators=(",", ":"), allow_nan=False)
                    handle.flush()
                    os.fsync(handle.fileno())
                os.replace(temporary, self._path(source_hash, digest).name, src_dir_fd=directory, dst_dir_fd=directory)
            except BaseException:
                _remove_file(directory, temporary)
                raise
            with contextlib.suppress(OSError):
                self._prune_open_directory(directory)
        finally:
            os.close(directory)

    def prune(self) -> None:
        """Drop expired records and stale save temporaries, then the oldest records past the bound.

        Only names this store owns are ever removed: regular records named exactly 64
        lowercase hex digits plus ``.json``, and ``.cloud-*.tmp`` temporaries from a save
        that died. Another file, a subdirectory, a symbolic link or its target, and a fresh
        concurrent temporary are left alone; one entry's error stops only that entry.
        """
        with contextlib.suppress(OSError):
            directory = os.open(self.directory, _STORE_OPEN_FLAGS)
            try:
                self._prune_open_directory(directory)
            finally:
                os.close(directory)

    @staticmethod
    def _prune_open_directory(directory: int) -> None:
        """Keep every operation relative to the same directory, even if it moves."""
        now, entries = _clock(), []
        for name in os.listdir(directory):
            try:
                info = os.stat(name, dir_fd=directory, follow_symlinks=False)
            except OSError:
                continue
            if not stat.S_ISREG(info.st_mode):
                continue
            if name.startswith(_TEMP_PREFIX) and name.endswith(_TEMP_SUFFIX):
                if now - info.st_mtime > CLOUD_STORE_TEMP_STALE_S:
                    _remove_file(directory, name)
            elif _RECORD_NAME.fullmatch(name):
                if now - info.st_mtime > CLOUD_STORE_RETENTION_S and _remove_file(directory, name):
                    continue
                entries.append((info.st_mtime, info.st_size, name))
        total = sum(size for _, size, _ in entries)
        for _, size, entry in sorted(entries):
            if total <= CLOUD_STORE_MAX_BYTES:
                break
            if _remove_file(directory, entry):
                total -= size

def _segments_from_rows(rows: object) -> list[CachedAlignedSegment]:
    segments = []
    for row in rows if isinstance(rows, list) else ():
        text, start, end = row["text"], row["start_s"], row["end_s"]
        if (not isinstance(text, str) or not text.strip() or type(start) not in (int, float)
                or type(end) not in (int, float) or not math.isfinite(start) or not math.isfinite(end)):
            raise ValueError("invalid segment")
        segments.append(CachedAlignedSegment(text=text, start_s=float(start), end_s=float(end)))
    return segments

def _parse_time(value: object) -> float | None:
    match = _TIME.match(value) if isinstance(value, str) else None
    if match is None:
        return None
    fraction = float("0." + match.group(7)) if match.group(7) else 0.0
    try:
        moment = datetime(*(int(part) for part in match.groups()[:6]), tzinfo=timezone.utc)
    except ValueError:
        return None
    return moment.timestamp() + fraction

def _json(text: str, what: str) -> dict:
    try:
        value = json.loads(text)
    except ValueError:
        value = None
    if not isinstance(value, dict):
        raise _fail("cloud-result-invalid", f"gcloud returned an unreadable {what}")
    return value

def deployed_digest(gcloud: _Gcloud, timeout: float = CALL_TIMEOUT_S) -> str:
    """The image digest the job runs now, or ``cloud-image-changed`` when it cannot be proven."""
    config = gcloud.config
    described = _json(gcloud.run(["run", "jobs", "describe", config.job, "--region", config.region, "--format=json"],
                                 timeout=timeout, stage="cloud.image", failure="cloud-job-failed"), "job description")
    try:
        match = _IMAGE_DIGEST.search(described["spec"]["template"]["spec"]["template"]["spec"]["containers"][0]["image"])
    except (KeyError, IndexError, TypeError):
        match = None
    if match is None:
        raise _fail("cloud-image-changed", "the deployed job image has no readable digest")
    return match.group(1)

def _execution_state(text: str, name: str, *, require_seconds: bool = True) -> dict:
    """One poll: ``running``, ``succeeded``, ``failed`` or ``timeout``, with seconds when known."""
    document = _json(text, "execution")
    try:
        metadata, status = document["metadata"], document["status"]
        conditions = status["conditions"]
        if metadata["name"] != name or not isinstance(conditions, list):
            raise ValueError
    except (KeyError, TypeError, ValueError):
        raise _fail("cloud-result-invalid", "the execution description is missing fields") from None
    completed = next((c for c in conditions if isinstance(c, dict) and c.get("type") == "Completed"), None)
    flag = completed.get("status") if completed else None
    start, end = _parse_time(status.get("startTime")), _parse_time(status.get("completionTime"))
    seconds = round(end - start, 3) if start is not None and end is not None and end >= start else None
    if flag == "True":
        # Cloud Run omits a count that is zero (proto3 JSON), so absent means 0.
        counts = [status.get(key, 0) for key in ("succeededCount", "failedCount", "cancelledCount")]
        if (require_seconds and seconds is None) or any(type(count) is not int or count < 0 for count in counts):
            raise _fail("cloud-result-invalid", "the finished execution is missing timing or counts")
        if counts[0] < 1 or counts[1] or counts[2]:
            return {"state": "failed", "seconds": seconds}
        return {"state": "succeeded", "seconds": seconds}
    if flag == "False":
        words = f"{completed.get('reason', '')} {completed.get('message', '')}"
        return {"state": "timeout" if _DEADLINE.search(words) else "failed", "seconds": seconds}
    return {"state": "running", "seconds": None}

def _validate_result(text: str, *, request_id: str, sha256: str, byte_count: int, duration: float,
                     image_digest: str, audio_duration: float | None) -> list[CachedAlignedSegment]:
    bad = lambda detail: _fail("cloud-result-invalid", f"cloud result {detail}")  # noqa: E731
    document = _json(text, "result")
    if document.get("schema") != RESULT_SCHEMA or document.get("requestID") != request_id:
        raise bad("is for another request")
    if document.get("sha256") != sha256 or document.get("byteCount") != byte_count:
        raise bad("does not match the uploaded audio")
    seconds = document.get("durationSeconds")
    if type(seconds) not in (int, float) or abs(seconds - duration) > 0.001:
        raise bad("has another duration")
    if document.get("modelHashes") != CLOUD_MODEL_HASHES:
        raise bad("names other model files")
    reported = document.get("imageDigest")
    if reported != image_digest:
        raise _fail("cloud-image-changed", "the job ran another image than the admitted one"
                    if _DIGEST.match(str(reported)) else "the job result carries no image digest")
    rows = document.get("cues")
    if not isinstance(rows, list) or not rows:
        raise bad("has no cues")
    kept = []
    for index, row in enumerate(rows):
        if not isinstance(row, dict) or row.get("id") != index or not isinstance(row.get("text"), str):
            raise bad("has malformed cues")
        kept.append({"text": row["text"].strip(), "start_s": row.get("start"), "end_s": row.get("end")})
    try:
        segments = _segments_from_rows(kept)
    except (ValueError, KeyError, TypeError):
        raise bad("has malformed cues") from None
    segments = [s for s in segments if s.start_s < s.end_s]  # untimed cues are dropped, as in local speech
    _require_storable(segments, audio_duration)
    return segments

def _prepare_pcm(audio_path: Path, scratch: Path) -> tuple[Path, str, int]:
    """Decode to 16 kHz mono s16le PCM and return its path, SHA-256 and byte count."""
    raw = scratch / "audio.raw"
    _bounded(["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", str(audio_path), "-vn", "-ac", "1",
              "-ar", "16000", "-f", "s16le", str(raw)],
             timeout=DECODE_TIMEOUT_S, stage="cloud.decode", failure="audio-decode-failed")
    digest, size = hashlib.sha256(), 0
    with raw.open("rb") as handle:
        while chunk := handle.read(1 << 20):
            digest.update(chunk)
            size += len(chunk)
    if size <= 0 or size % 2:
        raise _fail("audio-decode-failed", "the decoded audio is empty or not 16-bit PCM")
    return raw, digest.hexdigest(), size

def _run_job(gcloud: _Gcloud, audio_path: Path, audio_duration: float | None, work_dir: Path,
             source_hash: str = "") -> tuple[list[CachedAlignedSegment], dict]:
    config = gcloud.config
    if audio_duration is not None and audio_duration > CLOUD_MAX_AUDIO_SECONDS:
        raise _fail("cloud-too-long", f"{audio_duration:.0f}s of audio exceeds the cloud limit")
    digest = deployed_digest(gcloud)
    if digest != config.image_digest:
        raise _fail("cloud-image-changed", "the deployed job image is not the one admitted for this episode")
    work_dir.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix="cloud-", dir=work_dir))
    request_id = str(uuid.uuid4())
    uploaded = interrupted = keep_result = False
    try:
        raw, sha256, size = _prepare_pcm(audio_path, scratch)
        duration = size / BYTES_PER_SECOND
        if duration > CLOUD_MAX_AUDIO_SECONDS:
            raise _fail("cloud-too-long", f"{duration:.0f}s of audio exceeds the cloud limit")
        _worker_reporting.progress("cloud.upload", f"{size} bytes", 0.0)
        uploaded = True  # partial objects count: cleanup below deletes whatever exists
        gcloud.run(["storage", "cp", str(raw), gcloud.uri("in", request_id), "--quiet"],
                   timeout=TRANSFER_TIMEOUT_S, stage="cloud.upload", failure="cloud-job-failed")
        timeout_s = task_timeout_seconds(duration)
        # From submit onward a reply can be lost or Quit can interrupt reporting.
        # Keep any paid result until a definitive failure, invalid content or a save.
        keep_result = True
        execution_name = _execute(gcloud, request_id, sha256, size, duration, timeout_s,
                                  source_hash=source_hash, image_digest=digest)
        state = _wait(gcloud, execution_name, timeout_s)
        keep_result = state["state"] == "succeeded"
        seconds = state["seconds"]
        report = {"executionName": execution_name, "seconds": seconds,
                  "estimatedUSD": round(seconds * CLOUD_USD_PER_EXECUTION_SECOND, 6) if seconds is not None else None,
                  "imageDigest": digest, "requestID": request_id, "state": state["state"]}
        _worker_reporting.progress("cloud.execution", json.dumps(report, sort_keys=True))
        if state["state"] != "succeeded":
            raise _fail("cloud-timeout" if state["state"] == "timeout" else "cloud-job-failed",
                        f"cloud execution {execution_name} ended {state['state']}")
        _worker_reporting.progress("cloud.download", gcloud.uri("out", request_id), 0.0)
        result = scratch / "result.json"
        gcloud.run(["storage", "cp", gcloud.uri("out", request_id), str(result), "--quiet"],
                   timeout=TRANSFER_TIMEOUT_S, stage="cloud.download", failure="cloud-job-failed")
        try:
            if result.stat().st_size > MAX_RESULT_BYTES:
                raise _fail("cloud-result-invalid", "the cloud result is larger than allowed")
            segments = _validate_result(result.read_text(encoding="utf-8", errors="strict"), request_id=request_id,
                                        sha256=sha256, byte_count=size, duration=duration, image_digest=digest,
                                        audio_duration=audio_duration)
        except UnicodeDecodeError as error:
            keep_result = False  # actual result content, never an execution reply
            raise _fail("cloud-result-invalid", "the cloud result is not UTF-8") from error
        except WorkerError as error:
            if error.code in UNUSABLE_RESULT_CODES:
                keep_result = False
            raise
        return segments, report
    except (SystemExit, KeyboardInterrupt):
        interrupted = True  # Quit: clean up, but do not hold the exit for long
        raise
    finally:
        if uploaded:
            _delete_objects(gcloud, request_id, 10.0 if interrupted else CALL_TIMEOUT_S,
                            ("in",) if keep_result else ("in", "out"))
        shutil.rmtree(scratch, ignore_errors=True)

def _execute(gcloud: _Gcloud, request_id: str, sha256: str, size: int, duration: float, timeout_s: int,
             *, source_hash: str = "", image_digest: str = "") -> str:
    config = gcloud.config
    # `cloud.run` carries the request ID and is emitted before execute, so a Quit during
    # execute still leaves a worst-case entry the next launch can look up by that ID.
    _worker_reporting.progress(
        "cloud.run", json.dumps({"job": config.job, "sourceHash": source_hash, "imageDigest": image_digest}),
        0.0, request_id=request_id)
    try:
        started = gcloud.run(
            ["run", "jobs", "execute", config.job, "--region", config.region, "--async",
             f"--args={request_id},{sha256},{size},{duration:.6f}",
             # The ID is also an environment variable, so `findExecution` can match either.
             f"--update-env-vars=WILTED_REQUEST_ID={request_id}",
             f"--task-timeout={timeout_s}s", "--format=json"],
            timeout=CALL_TIMEOUT_S * 2, stage="cloud.run", failure="cloud-job-failed")
        metadata = _json(started, "execution").get("metadata")
        name = metadata.get("name") if isinstance(metadata, dict) else None
        if not isinstance(name, str) or not _NAME.match(name):
            raise _fail("cloud-result-invalid", "gcloud returned no execution name")
    except BaseException:
        # A failed, timed-out or unparsed execute may still have created the execution.
        # Only `findExecution` finding no such execution lets the app release the reservation.
        _worker_reporting.progress("cloud.submit-unconfirmed", f"job {config.job} may have been submitted",
                                   request_id=request_id)
        raise
    # The app records this name at once, so a Quit or crash before the first poll still
    # leaves a named execution for the next launch to cancel. It releases no reservation.
    _worker_reporting.progress("cloud.submitted", f"job {config.job} submitted",
                               execution_name=name, request_id=request_id)
    return name

def _wait(gcloud: _Gcloud, name: str, timeout_s: int) -> dict:
    """Poll with short bounded calls. Quit (SIGTERM) or overrun cancels the execution."""
    config = gcloud.config
    limit = min(timeout_s + EXECUTION_GRACE_S, config.max_wait_seconds or math.inf)
    started, failures = _monotonic(), 0
    try:
        while True:
            try:
                state = _execution_state(gcloud.run(
                    ["run", "jobs", "executions", "describe", name, "--region", config.region, "--format=json"],
                    timeout=CALL_TIMEOUT_S, stage="cloud.run", failure="cloud-job-failed"), name)
                failures = 0
            except WorkerError as error:
                failures += 1
                if error.code == "cloud-auth" or failures >= MAX_POLL_FAILURES:
                    raise
                state = {"state": "running", "seconds": None}
            if state["state"] != "running":
                return state
            elapsed = _monotonic() - started
            if elapsed >= limit:
                raise _fail("cloud-timeout", f"cloud execution {name} did not finish within {limit:.0f}s")
            _worker_reporting.progress("cloud.run", f"{name} running for {elapsed:.0f}s", min(0.99, elapsed / limit))
            _sleep(config.poll_seconds)
    except BaseException:
        _cancel(gcloud, name)
        raise

def _cancel(gcloud: _Gcloud, name: str) -> None:
    with contextlib.suppress(WorkerError):
        gcloud.run(["run", "jobs", "executions", "cancel", name, "--region", gcloud.config.region, "--quiet"],
                   timeout=CANCEL_TIMEOUT_S, stage="cloud.cancel", failure="cloud-job-failed")

def _delete_objects(gcloud: _Gcloud, request_id: str, timeout: float, prefixes: tuple = ("in", "out")) -> None:
    for prefix in prefixes:
        try:
            gcloud.run(["storage", "rm", gcloud.uri(prefix, request_id), "--quiet"],
                       timeout=timeout, stage="cloud.cleanup", failure="cloud-job-failed")
        except WorkerError as error:
            if not _MISSING.search(str(error)):
                _worker_reporting.progress("cloud.cleanup.failed", f"{prefix}/{request_id}: {error.code}")

def cloud_segments(request: dict, audio_path: Path, source_hash: str, audio_duration: float | None,
                   *, read_only: bool) -> tuple[list[CachedAlignedSegment], dict | None]:
    """Return the saved cloud transcript, running one job first unless ``read_only``.

    Returns ``(segments, report)``; ``report`` names the execution, seconds and estimated
    USD for a fresh run and is ``None`` when the saved transcript was reused.
    """
    if not isinstance(source_hash, str) or not source_hash:
        raise _fail("invalid-request", "cloud transcription requires sourceHash")
    config = CloudConfig.from_request(request)
    store = TranscriptStore(config.store_directory)
    saved = store.load(source_hash, config.image_digest)
    if saved is not None:
        _worker_reporting.progress("cloud.transcript.reused", f"{len(saved)} segments")
        return saved, None
    if read_only:
        raise _fail("cloud-transcript-missing", "no saved cloud transcript for this episode; run the transcript stage first")
    work_dir = Path(request.get("workDir") or tempfile.gettempdir()) / "wilted-pipeline"
    gcloud = _Gcloud(config)
    segments, report = _run_job(gcloud, audio_path, audio_duration, work_dir, source_hash)
    try:
        store.save(source_hash, config.image_digest, segments, report)
    except OSError as error:
        # The result stays in the bucket: the job is paid for, and a retry can reuse it.
        raise _fail("cloud-store-unavailable", "the cloud transcript could not be saved") from error
    saved_cloud_result(gcloud, report["requestID"], len(segments))
    return segments, report

def saved_cloud_result(gcloud: _Gcloud, request_id: str, count: int) -> None:
    """Report ``cloud.saved`` and only then delete ``out/<id>.json``."""
    _worker_reporting.progress("cloud.saved", f"{count} segments", request_id=request_id)
    _delete_objects(gcloud, request_id, CALL_TIMEOUT_S, ("out",))
