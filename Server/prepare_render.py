"""Run the pinned Wilted worker for one downloaded episode and publish its audio.

The job owns the download and transcript; this module seeds the worker's
transcript store, runs ``wilted_pipeline.py`` as a separate process, validates
the answer, and uploads ``prep/<id>/ready.mp3`` before the caller records the
result. ``wilted_worker`` is imported lazily so Server unit tests can inject
fakes without the worker tree.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import math
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Mapping, Sequence

from Server.media_shims import MAX_INPUT_BYTES
from Server.transcribe_job import HttpTransport, ObjectExists, TransportError

MAX_CHILD_BYTES = 16 * 1024 * 1024
ZERO_IMAGE_DIGEST = "sha256:" + "0" * 64
WORKER_PATH = Path("/worker/wilted_pipeline.py")
READY_CONTENT_TYPE = "audio/mpeg"
CLOUD_MODEL = "cloud-parakeet-0.6b-v3-int8"
_PLACEHOLDER_CLOUD = {
    "bucket": "wilted-transcription-worker",
    "job": "wilted-transcription",
    "region": "us-central1",
    "project": "wilted-transcription",
}
_FAILURE_CODE = re.compile(r"[a-z][a-z0-9_-]{0,63}\Z")
_PATH_KEYS = frozenset({
    "audioPath", "labellerCuesPath", "outputPath", "workDir", "sourcePath", "storeDirectory",
})


class PrepareTransport(HttpTransport):
    """The job's storage client: the shared one plus a create-only streaming upload."""

    def stream_create(self, bucket: str, name: str, source: BinaryIO, length: int,
                      content_type: str) -> None:
        """Upload ``length`` bytes from ``source`` only when the object is absent."""
        query = urllib.parse.urlencode({
            "uploadType": "media", "name": name, "ifGenerationMatch": "0"})
        url = f"{self._storage}/upload/storage/v1/b/{bucket}/o?{query}"
        for attempt in range(3):
            if attempt:
                source.seek(0)
            headers = {"Authorization": f"Bearer {self._bearer()}",
                       "Content-Type": content_type, "Content-Length": str(length)}
            request = urllib.request.Request(url, data=source, method="POST", headers=headers)
            try:
                with self._opener.open(request, timeout=60) as response:
                    if response.status not in {200, 201}:
                        raise TransportError(f"http_{response.status}")
                    response.read()
                    return
            except urllib.error.HTTPError as error:
                error.close()
                if error.code in {409, 412}:
                    raise ObjectExists("object_exists") from None
                if error.code not in {429, 500, 502, 503, 504} or attempt == 2:
                    raise TransportError(f"http_{error.code}") from None
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                if attempt == 2:
                    raise TransportError("network_unavailable") from None
            self._sleep(1.0 + attempt)


class RenderRejected(ValueError):
    """A fixed failure identifier for the prepare job's worker or output."""


@dataclass(frozen=True, slots=True)
class AlignedSegment:
    """One transcript segment on the original audio clock, at 3 decimals."""

    text: str
    start_s: float
    end_s: float


@dataclass(slots=True)
class LabelledTranscript:
    """The one cue list shared by prompts, validation, the result and digest."""

    segments: tuple[AlignedSegment, ...]
    cues: list[dict[str, object]]
    digest: str


@dataclass(frozen=True, slots=True)
class Rendered:
    """The validated worker answer and the bytes ready to publish."""

    path: Path
    sha256: str
    byte_count: int
    changed: bool
    worker: dict[str, object]


def _valid_failure_code(value: object) -> bool:
    return isinstance(value, str) and _FAILURE_CODE.fullmatch(value) is not None


def _build_cues(segments: Sequence[AlignedSegment]) -> list[dict[str, object]]:
    from wilted_worker.labeller_cues import build_labeller_cues
    return build_labeller_cues(segments)


def _serialize_cues(cues: Sequence[Mapping[str, object]]) -> tuple[bytes, str]:
    from wilted_worker.labeller_cues import serialize_labeller_cues
    return serialize_labeller_cues(cues)


def _save_store(store_directory: Path, source_hash: str, image_digest: str,
                segments: Sequence[AlignedSegment], execution: dict[str, object]) -> None:
    from wilted_worker.cloud_transcript import TranscriptStore
    TranscriptStore(Path(store_directory)).save(
        source_hash, image_digest, list(segments), execution)


def aligned_segments(raw_cues: Sequence[object],
                     duration: float) -> tuple[AlignedSegment, ...]:
    """Turn validated transcript cues into 3-decimal segments for the worker.

    The last cue ends exactly at ``duration``; rounding it up would place it, and
    any ad break ending there, outside the episode. A row with no length left is
    dropped, as the Mac does, because the worker's transcript store refuses it.
    """
    limit = math.floor(duration * 1000) / 1000
    rows: list[AlignedSegment] = []
    for cue in raw_cues:
        if isinstance(cue, Mapping):
            text, start, end = cue["text"], cue["start"], cue["end"]
        else:
            text, start, end = cue.text, cue.start, cue.end  # type: ignore[attr-defined]
        first, last = min(round(float(start), 3), limit), min(round(float(end), 3), limit)
        if first < last:
            rows.append(AlignedSegment(str(text).strip(), first, last))
    if not rows:
        raise RenderRejected("render_failed")
    return tuple(rows)


def labeller_transcript(raw_cues: Sequence[object], duration: float) -> LabelledTranscript:
    """Build the worker's canonical cue list and digest once for the whole run."""
    segments = aligned_segments(raw_cues, duration)
    try:
        built = list(_build_cues(segments))
        _payload, digest = _serialize_cues(built)
    except RenderRejected:
        raise
    except Exception:
        raise RenderRejected("render_failed") from None
    if not isinstance(digest, str) or len(digest) != 64:
        raise RenderRejected("render_failed")
    return LabelledTranscript(segments, [dict(row) for row in built], digest)


def _labelled_breaks(ads: Mapping[str, object]) -> list[dict[str, object]]:
    rows = ads.get("breaks")
    if not isinstance(rows, list):
        return []
    result = []
    for row in rows:
        if not isinstance(row, Mapping):
            continue
        advertisers = row.get("advertisers")
        result.append({
            "start": row.get("startSeconds"),
            "end": row.get("endSeconds"),
            "kind": row.get("kind"),
            "label": row.get("label"),
            "advertisers": list(advertisers) if isinstance(advertisers, list) else [],
        })
    return result


def build_worker_request(*, source: Path, output_path: Path, work_dir: Path,
                         store_directory: Path, source_sha256: str,
                         image_digest: str, options: Mapping[str, object],
                         ads: Mapping[str, object], transcript: LabelledTranscript) -> dict[str, object]:
    """Build the allowlisted worker request for one ad outcome."""
    outcome = ads.get("outcome")
    request: dict[str, object] = {
        "protocolVersion": 2,
        "audioPath": str(source),
        "outputPath": str(output_path),
        "workDir": str(work_dir),
        "transcriptPolicy": "alwaysTranscribe",
        "allowSpeechToText": True,
        "removeAds": False,
        "sourceHash": source_sha256,
        "alignedTranscriptModel": CLOUD_MODEL,
        "cloudTranscript": {
            **_PLACEHOLDER_CLOUD,
            "imageDigest": image_digest,
            "storeDirectory": str(store_directory),
        },
    }
    if options.get("removeSelfPromotion") is True:
        request["removeSelfPromotion"] = True
    if "episodeTitle" in options:
        request["episodeTitle"] = options["episodeTitle"]
    if "episodeNotes" in options:
        request["episodeNotes"] = options["episodeNotes"]
    leveling = options.get("evenOutVoiceLoudness") is True
    if outcome == "checked":
        version = options.get("labellerPromptVersion")
        if not isinstance(version, str) or not version:
            raise RenderRejected("render_failed")
        request.update({
            "adStage": "cut",
            "removeAds": True,
            "labelledBreaks": _labelled_breaks(ads),
            "labellerCuesDigest": transcript.digest,
            "labellerProvider": "google",
            "labellerModelID": "gemini-helium",
            "labellerLevel": "low",
            "labellerPromptVersion": version,
        })
        if leveling:
            request["evenOutVoiceLoudness"] = True
    else:
        request["removeAds"] = False
        # A failed ad check keeps the original bytes unlevelled.
        if outcome != "failed" and leveling:
            request["evenOutVoiceLoudness"] = True
    return request


def _child_environment(env: Mapping[str, str]) -> dict[str, str]:
    return {
        "PATH": env.get("PATH") or "/usr/local/bin:/usr/bin:/bin",
        "PYTHONPATH": env.get("PYTHONPATH") or "/worker/runtime:/worker:/deps:/",
        "TMPDIR": env.get("TMPDIR") or tempfile.gettempdir(),
        "PYTHONDONTWRITEBYTECODE": "1",
        "LANG": env.get("LANG") or "C.UTF-8",
    }


def _kill_group(process: subprocess.Popen) -> None:
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        try:
            process.kill()
        except OSError:
            pass
    try:
        process.wait(timeout=5)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _run_child(request: Mapping[str, object], child_environment: Mapping[str, str],
               timeout_seconds: float, work_dir: Path) -> tuple[int, bytes]:
    """Run the worker with seekable temporary stdin, bounded stdout and process group."""
    if not isinstance(timeout_seconds, (int, float)) or not math.isfinite(timeout_seconds):
        raise RenderRejected("render_failed")
    budget = float(timeout_seconds)
    if budget <= 0.0:
        raise RenderRejected("render_timeout")
    work_dir.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(request, sort_keys=True, separators=(",", ":"),
                         ensure_ascii=False, allow_nan=False).encode("utf-8")
    started = time.monotonic()
    hard_deadline = started + budget
    descriptor: int | None = None
    name: str | None = None
    stdin_file: BinaryIO | None = None
    process: subprocess.Popen | None = None
    try:
        descriptor, name = tempfile.mkstemp(prefix="worker-stdout-", suffix=".json", dir=work_dir)
        try:
            stdin_file = tempfile.TemporaryFile(mode="w+b", dir=work_dir)
            stdin_file.write(payload)
            stdin_file.flush()
            stdin_file.seek(0)
        except OSError:
            raise RenderRejected("render_failed") from None
        if time.monotonic() >= hard_deadline:
            raise RenderRejected("render_timeout")
        command = [
            sys.executable, "-B", str(WORKER_PATH),
            "--cloud-render-deadline", f"{hard_deadline:.6f}",
            "--cloud-render-budget", f"{budget:.6f}",
        ]
        try:
            process = subprocess.Popen(
                command, stdin=stdin_file,
                stdout=descriptor, stderr=subprocess.DEVNULL, cwd=str(work_dir),
                env=dict(child_environment), start_new_session=True, close_fds=True)
        except OSError:
            raise RenderRejected("render_failed") from None
        os.close(descriptor)
        descriptor = None
        stdin_file.close()
        stdin_file = None
        timed_out = oversize = False
        while True:
            code = process.poll()
            try:
                size = os.stat(name).st_size
            except OSError:
                size = 0
            if size > MAX_CHILD_BYTES:
                oversize = True
                break
            if code is not None:
                break
            remaining = hard_deadline - time.monotonic()
            if remaining <= 0.0:
                timed_out = True
                break
            time.sleep(min(0.05, remaining))
        if timed_out:
            raise RenderRejected("render_timeout")
        if oversize:
            raise RenderRejected("render_failed")
        with open(name, "rb") as source:
            data = source.read(MAX_CHILD_BYTES + 1)
        if len(data) > MAX_CHILD_BYTES:
            raise RenderRejected("render_failed")
        return int(process.returncode or 0), data
    finally:
        if descriptor is not None:
            with contextlib.suppress(OSError):
                os.close(descriptor)
        if stdin_file is not None:
            with contextlib.suppress(OSError):
                stdin_file.close()
        if process is not None:
            # Every path: the worker's own ffmpeg can outlive it or a stop signal.
            _kill_group(process)
        if name is not None:
            Path(name).unlink(missing_ok=True)


def _reject_constant(_value: str) -> object:
    raise ValueError("invalid constant")


def _parse_answer(returncode: int, data: bytes) -> dict[str, object]:
    try:
        answer = json.loads(data.decode("utf-8"), parse_constant=_reject_constant)
    except (UnicodeDecodeError, ValueError, TypeError, RecursionError):
        raise RenderRejected("render_failed") from None
    if type(answer) is not dict:
        raise RenderRejected("render_failed")
    if answer.get("ok") is not True:
        code = answer.get("code")
        raise RenderRejected(code if _valid_failure_code(code) else "render_failed")
    if returncode != 0:
        raise RenderRejected("render_failed")
    return answer


def _scrub_paths(value: object) -> object:
    if isinstance(value, Mapping):
        cleaned: dict[str, object] = {}
        for key, item in value.items():
            if isinstance(key, str) and (key in _PATH_KEYS or key.endswith("Path")):
                continue
            cleaned[str(key)] = _scrub_paths(item)
        return cleaned
    if isinstance(value, list):
        return [_scrub_paths(item) for item in value]
    return value


def _file_digest(path: Path) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest(), size


def render_worker(*, source: Path, source_sha256: str, source_byte_count: int,
                  audio_seconds: float, options: Mapping[str, object],
                  ads: Mapping[str, object], transcript: LabelledTranscript,
                  execution: str, image_digest: str, env: Mapping[str, str],
                  work_root: Path, timeout_seconds: float | None = None) -> Rendered:
    """Seed the store, run the worker, and validate what it produced."""
    ready_digest = image_digest or ZERO_IMAGE_DIGEST
    if not isinstance(audio_seconds, (int, float)) or not math.isfinite(audio_seconds):
        raise RenderRejected("render_failed")
    if timeout_seconds is None:
        render_limit = audio_seconds / 10.0 + 300.0
    else:
        if not isinstance(timeout_seconds, (int, float)) or not math.isfinite(timeout_seconds):
            raise RenderRejected("render_failed")
        render_limit = float(timeout_seconds)
        if render_limit <= 0.0:
            raise RenderRejected("render_timeout")
    root = Path(work_root)
    work_dir = root / "render-work"
    store_dir = root / "transcript-store"
    output_path = root / "prepared.mp3"
    work_dir.mkdir(parents=True, exist_ok=True)
    request = build_worker_request(
        source=source, output_path=output_path, work_dir=work_dir,
        store_directory=store_dir, source_sha256=source_sha256,
        image_digest=ready_digest, options=options, ads=ads, transcript=transcript)
    try:
        _save_store(store_dir, source_sha256, ready_digest, transcript.segments,
                    {"executionName": execution} if execution else {})
    except RenderRejected:
        raise
    except Exception:
        raise RenderRejected("render_failed") from None
    returncode, data = _run_child(request, _child_environment(env), render_limit, work_dir)
    answer = _parse_answer(returncode, data)
    changed = answer.get("audioChanged") is True
    if changed:
        if answer.get("audioPath") != str(output_path):
            raise RenderRejected("render_failed")
        ready_path = output_path
        if ready_path.is_symlink() or not ready_path.is_file():
            raise RenderRejected("render_failed")
    else:
        ready_path = Path(source)
        if ready_path.is_symlink() or not ready_path.is_file():
            raise RenderRejected("render_failed")
    try:
        digest, size = _file_digest(ready_path)
    except OSError:
        raise RenderRejected("render_failed") from None
    if size <= 0:
        raise RenderRejected("render_failed")
    # The worker always encodes at libmp3lame's 128 kbps, which can be several
    # times a low-bitrate source, so length sets a second bound (16,000 bytes a second).
    limit = max(source_byte_count * 5 // 4, int(audio_seconds * 16_000 * 5 // 4))
    if size > min(MAX_INPUT_BYTES, limit + 1_000_000):
        raise RenderRejected("output_too_large")
    return Rendered(ready_path, digest, size, changed, _scrub_paths(answer))  # type: ignore[arg-type]


def publish_ready(transport: object, bucket: str, request_id: str, path: Path,
                  byte_count: int) -> str:
    """Upload prep/<id>/ready.mp3 once, streaming from disk, and check its size."""
    name = f"prep/{request_id}/ready.mp3"
    try:
        try:
            size, _generation = transport.stat(bucket, name)  # type: ignore[attr-defined]
        except TransportError as error:
            if str(error) != "http_404":
                raise
            with path.open("rb") as source:
                # A reply can be lost after the object was committed, so whatever
                # the upload reported, the stored size decides.
                with contextlib.suppress(ObjectExists, TransportError):
                    transport.stream_create(  # type: ignore[attr-defined]
                        bucket, name, source, byte_count, READY_CONTENT_TYPE)
            size, _generation = transport.stat(bucket, name)  # type: ignore[attr-defined]
    except (TransportError, OSError):
        raise RenderRejected("ready_upload_failed") from None
    if size != byte_count:
        raise RenderRejected("ready_size_mismatch")
    return name
