"""Cloud job entrypoint: transcribe one uploaded PCM object into cue JSON.

The Mac uploads ``in/<id>.raw`` (16 kHz mono s16le PCM) to one private bucket
and starts this job with the request id, the expected SHA-256, the byte count
and the duration. The job reads the object in 35 s windows through the GCS
JSON API with the metadata-server token (standard library only, no keys),
verifies the hash incrementally, and writes ``out/<id>.json``. Nothing is
written unless every check passes.

Usage: ``python -m Server.transcribe_job <request-id> <sha256> <bytes> <seconds>``
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Callable, Iterator, Mapping, Protocol, Sequence

from Server.cues import MAX_CUES
from Server.runtime import RuntimeRejected
from Server.speech import SAMPLE_RATE, OfflineSpeechEngine, SpeechTranscript


BYTES_PER_SECOND = SAMPLE_RATE * 2
WINDOW_SECONDS = 35
WINDOW_BYTES = WINDOW_SECONDS * BYTES_PER_SECOND
MAX_AUDIO_SECONDS = 4 * 60 * 60
MAX_INPUT_BYTES = MAX_AUDIO_SECONDS * BYTES_PER_SECOND
MAX_CUE_TEXT_BYTES = 8192
MAX_OUTPUT_BYTES = 16 * 1024 * 1024
DURATION_TOLERANCE = 0.001
OUTPUT_SCHEMA = 1

DEFAULT_STORAGE = "https://storage.googleapis.com"
DEFAULT_METADATA = "http://metadata.google.internal"
_TOKEN_PATH = "/computeMetadata/v1/instance/service-accounts/default/token"
_REQUEST_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{7,63}\Z")
_SHA256 = re.compile(r"[0-9a-f]{64}\Z")
_BUCKET = re.compile(r"[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]\Z")
_IMAGE_DIGEST = re.compile(r"sha256:[0-9a-f]{64}\Z")
_ERROR_CODE = re.compile(r"[a-z][a-z0-9_-]{0,63}\Z")
_LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}


class JobRejected(ValueError):
    """The request, object or result failed a check; nothing was written."""


class TransportError(OSError):
    """A storage or metadata-server call failed."""


class ObjectExists(TransportError):
    """A create-only object write found an existing generation."""


class Transport(Protocol):
    """The storage operations the jobs need, keyed by exact object name."""

    def stat(self, bucket: str, name: str) -> tuple[int, str]:
        """Return ``(size, generation)`` for one object."""

    def read_range(self, bucket: str, name: str, generation: str, start: int, length: int) -> bytes:
        """Return exactly ``length`` bytes from ``start`` of one pinned generation."""

    def write(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        """Create or replace one object."""

    def create(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        """Create one object only when no generation exists."""

    def delete(self, bucket: str, name: str) -> bool:
        """Delete one object; return whether it existed."""

    def stream_read(self, bucket: str, name: str, generation: str, length: int,
                    sink: BinaryIO) -> None:
        """Copy one pinned object into a caller-owned stream."""


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow a redirect, so the bearer token cannot leave its host."""

    def redirect_request(self, *args, **kwargs):  # noqa: D102
        return None


class HttpTransport:
    """GCS JSON API client authenticated by the metadata-server token."""

    def __init__(self, *, storage: str = DEFAULT_STORAGE, metadata: str = DEFAULT_METADATA,
                 sleep: Callable[[float], None] = time.sleep,
                 clock: Callable[[], float] = time.monotonic,
                 opener: object | None = None) -> None:
        self._storage = storage.rstrip("/")
        self._metadata = metadata.rstrip("/")
        self._sleep = sleep
        self._clock = clock
        self._opener = opener or urllib.request.build_opener(
            urllib.request.ProxyHandler({}), _NoRedirect)
        self._token = ""
        self._token_expires = 0.0

    def stat(self, bucket: str, name: str) -> tuple[int, str]:
        url = f"{self._object_url(bucket, name)}?fields=size,generation"
        body = self._call("GET", url, authorized=True)
        try:
            info = json.loads(body)
            size, generation = int(info["size"]), str(info["generation"])
        except (ValueError, KeyError, TypeError):
            raise TransportError("gcs_metadata_invalid") from None
        if size < 0 or not generation.isdigit():
            raise TransportError("gcs_metadata_invalid")
        return size, generation

    def read_range(self, bucket: str, name: str, generation: str, start: int, length: int) -> bytes:
        query = urllib.parse.urlencode({"alt": "media", "generation": generation})
        data = self._call("GET", f"{self._object_url(bucket, name)}?{query}", authorized=True,
                          headers={"Range": f"bytes={start}-{start + length - 1}"},
                          accept={200, 206})
        if len(data) != length:
            raise TransportError("gcs_read_short")
        return data

    def write(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        query = urllib.parse.urlencode({"uploadType": "media", "name": name})
        url = f"{self._storage}/upload/storage/v1/b/{bucket}/o?{query}"
        self._call("POST", url, authorized=True, data=data, headers={"Content-Type": content_type})

    def create(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        query = urllib.parse.urlencode({"uploadType": "media", "name": name, "ifGenerationMatch": "0"})
        url = f"{self._storage}/upload/storage/v1/b/{bucket}/o?{query}"
        try:
            self._call("POST", url, authorized=True, data=data,
                       headers={"Content-Type": content_type}, accept={200, 201})
        except TransportError as error:
            if str(error) in {"http_412", "http_409"}:
                raise ObjectExists("object_exists") from None
            raise

    def delete(self, bucket: str, name: str) -> bool:
        try:
            self._call("DELETE", self._object_url(bucket, name), authorized=True, accept={200, 204})
        except TransportError as error:
            if str(error) == "http_404":
                return False
            raise
        return True

    def stream_read(self, bucket: str, name: str, generation: str, length: int,
                    sink: BinaryIO, *, chunk_bytes: int = 1024 * 1024) -> None:
        if type(length) is not int or length < 0:
            raise TransportError("invalid_length")
        offset = 0
        while offset < length:
            size = min(chunk_bytes, length - offset)
            data = self.read_range(bucket, name, generation, offset, size)
            if len(data) != size:
                raise TransportError("gcs_read_short")
            try:
                written = sink.write(data)
            except Exception:
                raise TransportError("staging_write_failed") from None
            if written != len(data):
                raise TransportError("staging_write_failed")
            offset += size

    def stream_write(self, bucket: str, name: str, source: BinaryIO, length: int,
                     content_type: str) -> None:
        if type(length) is not int or length < 0:
            raise TransportError("invalid_length")
        query = urllib.parse.urlencode({"uploadType": "media", "name": name})
        url = f"{self._storage}/upload/storage/v1/b/{bucket}/o?{query}"
        for attempt in range(3):
            if attempt:
                try:
                    source.seek(0)
                except (AttributeError, OSError):
                    raise TransportError("network_unavailable") from None
            headers = {"Authorization": f"Bearer {self._bearer()}",
                       "Content-Type": content_type, "Content-Length": str(length)}
            request = urllib.request.Request(url, data=source if length else b"",
                                             method="POST", headers=headers)
            try:
                with self._opener.open(request, timeout=60) as response:
                    if response.status not in {200, 201}:
                        raise TransportError(f"http_{response.status}")
                    response.read()
                    return
            except urllib.error.HTTPError as error:
                error.close()
                if error.code not in {429, 500, 502, 503, 504} or attempt == 2:
                    raise TransportError(f"http_{error.code}") from None
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                if attempt == 2:
                    raise TransportError("network_unavailable") from None
            self._sleep(1.0 + attempt)
        raise TransportError("network_unavailable")

    def _object_url(self, bucket: str, name: str) -> str:
        return f"{self._storage}/storage/v1/b/{bucket}/o/{urllib.parse.quote(name, safe='')}"

    def _bearer(self) -> str:
        if self._token and self._clock() < self._token_expires - 60:
            return self._token
        body = self._call("GET", self._metadata + _TOKEN_PATH, authorized=False,
                          headers={"Metadata-Flavor": "Google"})
        try:
            info = json.loads(body)
            token, lifetime = str(info["access_token"]), float(info["expires_in"])
        except (ValueError, KeyError, TypeError):
            raise TransportError("metadata_token_invalid") from None
        if not token or not math.isfinite(lifetime):
            raise TransportError("metadata_token_invalid")
        self._token, self._token_expires = token, self._clock() + lifetime
        return token

    def _call(self, method: str, url: str, *, authorized: bool, data: bytes | None = None,
              headers: Mapping[str, str] | None = None, accept: set[int] = frozenset({200})) -> bytes:
        for attempt in range(3):
            request_headers = dict(headers or {})
            if authorized:
                request_headers["Authorization"] = f"Bearer {self._bearer()}"
            request = urllib.request.Request(url, data=data, method=method, headers=request_headers)
            try:
                with self._opener.open(request, timeout=60) as response:
                    if response.status not in accept:
                        raise TransportError(f"http_{response.status}")
                    return response.read()
            except urllib.error.HTTPError as error:
                error.close()
                if error.code not in {429, 500, 502, 503, 504} or attempt == 2:
                    raise TransportError(f"http_{error.code}") from None
            except (urllib.error.URLError, TimeoutError, ConnectionError):
                if attempt == 2:
                    raise TransportError("network_unavailable") from None
            self._sleep(1.0 + attempt)
        raise TransportError("network_unavailable")


class PinnedObjects:
    """One bucket and one request id: the only two object names the job may touch."""

    def __init__(self, transport: Transport, bucket: str, request_id: str) -> None:
        self._transport = transport
        self._bucket = bucket
        self.input_name = f"in/{request_id}.raw"
        self.output_name = f"out/{request_id}.json"

    def stat(self, name: str) -> tuple[int, str]:
        self._allow(name, self.input_name)
        return self._transport.stat(self._bucket, name)

    def read_range(self, name: str, generation: str, start: int, length: int) -> bytes:
        self._allow(name, self.input_name)
        return self._transport.read_range(self._bucket, name, generation, start, length)

    def write(self, name: str, data: bytes) -> None:
        self._allow(name, self.output_name)
        self._transport.write(self._bucket, name, data, "application/json")

    @staticmethod
    def _allow(name: str, allowed: str) -> None:
        if name != allowed:
            raise JobRejected("object_path_rejected")


@dataclass(frozen=True, slots=True)
class JobRequest:
    request_id: str
    sha256: str
    byte_count: int
    duration: float


def parse_request(argv: Sequence[str]) -> JobRequest:
    """Validate the four job arguments before any network call."""
    if len(argv) != 4:
        raise JobRejected("usage_invalid")
    request_id, sha256, raw_bytes, raw_duration = argv
    if not _REQUEST_ID.match(request_id):
        raise JobRejected("request_id_invalid")
    if not _SHA256.match(sha256):
        raise JobRejected("sha256_invalid")
    try:
        if not raw_bytes.isascii() or not raw_bytes.isdigit():
            raise ValueError
        byte_count = int(raw_bytes)
        duration = float(raw_duration)
    except ValueError as error:
        raise JobRejected("arguments_invalid") from error
    if byte_count <= 0 or byte_count % 2:
        raise JobRejected("byte_count_invalid")
    if byte_count > MAX_INPUT_BYTES:
        raise JobRejected("byte_count_too_large")
    if not math.isfinite(duration) or duration <= 0 or duration > MAX_AUDIO_SECONDS:
        raise JobRejected("duration_invalid")
    if abs(duration - byte_count / BYTES_PER_SECOND) > DURATION_TOLERANCE:
        raise JobRejected("duration_mismatch")
    return JobRequest(request_id, sha256, byte_count, duration)


class VerifiedInput:
    """Yield 35 s PCM windows while hashing every byte exactly once."""

    def __init__(self, objects: PinnedObjects, generation: str, request: JobRequest) -> None:
        self._objects = objects
        self._generation = generation
        self._request = request
        self._digest = hashlib.sha256()
        self._read = 0

    def windows(self, progress: Callable[[int], None] | None = None) -> Iterator[tuple[int, bytes]]:
        """Yield ``(offset_samples, pcm)`` without keeping earlier windows."""
        total = self._request.byte_count
        while self._read < total:
            length = min(WINDOW_BYTES, total - self._read)
            data = self._objects.read_range(self._objects.input_name, self._generation,
                                            self._read, length)
            if len(data) != length:
                raise JobRejected("object_read_short")
            self._digest.update(data)
            offset = self._read // 2
            self._read += length
            yield offset, data
            if progress is not None:
                progress(self._read)

    def verify(self) -> None:
        """Fail unless the whole object was read and matches the expected hash."""
        if self._read != self._request.byte_count:
            raise JobRejected("object_read_incomplete")
        if self._digest.hexdigest() != self._request.sha256:
            raise JobRejected("sha256_mismatch")


def _peak_memory_bytes() -> int:
    import resource
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return peak if sys.platform == "darwin" else peak * 1024


def validated_cues(transcript: SpeechTranscript, duration: float) -> list[dict[str, object]]:
    """Check ordering and Swift storage limits; return JSON-ready cues."""
    if abs(transcript.duration - duration) > DURATION_TOLERANCE:
        raise JobRejected("transcript_duration_mismatch")
    cues = transcript.cues
    if not cues or len(cues) > MAX_CUES:
        raise JobRejected("cue_count_invalid")
    rows: list[dict[str, object]] = []
    previous_start = 0.0
    for index, cue in enumerate(cues):
        text = cue.text.strip()
        if (cue.id != index or not text or len(text.encode("utf-8")) > MAX_CUE_TEXT_BYTES
                or not math.isfinite(cue.start) or not math.isfinite(cue.end)
                or cue.start < previous_start or cue.end < cue.start
                or cue.start >= duration):
            raise JobRejected("cue_invalid")
        previous_start = cue.start
        rows.append({"id": cue.id, "start": cue.start, "end": cue.end, "text": text})
    return rows


def _validated_cues(transcript: SpeechTranscript, request: JobRequest) -> list[dict[str, object]]:
    """Check a legacy transcription reply against its requested duration."""
    return validated_cues(transcript, request.duration)


def _loopback_only(value: str, default: str) -> str:
    """Allow an endpoint override only for a loopback test server."""
    if not value:
        return default
    parts = urllib.parse.urlsplit(value)
    if parts.scheme != "http" or parts.hostname not in _LOOPBACK_HOSTS:
        raise JobRejected("endpoint_rejected")
    return value


def run(argv: Sequence[str], env: Mapping[str, str], *,
        transport: Transport | None = None,
        engine_factory: Callable[[Path], OfflineSpeechEngine] = OfflineSpeechEngine,
        clock: Callable[[], float] = time.monotonic,
        report: Callable[[str], None] = lambda line: print(line, flush=True)) -> dict[str, object]:
    """Execute one job and return the document it wrote."""
    request = parse_request(argv)
    bucket = env.get("WILTED_TRANSCRIBE_BUCKET", "")
    if not _BUCKET.match(bucket):
        raise JobRejected("bucket_invalid")
    image_digest = env.get("WILTED_IMAGE_DIGEST", "")
    if image_digest and not _IMAGE_DIGEST.match(image_digest):
        raise JobRejected("image_digest_invalid")
    if transport is None:
        transport = HttpTransport(
            storage=_loopback_only(env.get("WILTED_GCS_ENDPOINT", ""), DEFAULT_STORAGE),
            metadata=_loopback_only(env.get("WILTED_METADATA_ENDPOINT", ""), DEFAULT_METADATA))
    objects = PinnedObjects(transport, bucket, request.request_id)

    size, generation = objects.stat(objects.input_name)
    if size > MAX_INPUT_BYTES:
        raise JobRejected("object_too_large")
    if size != request.byte_count:
        raise JobRejected("object_size_mismatch")

    engine = engine_factory(Path(env.get("WILTED_MODEL_DIR", "/model")))
    source = VerifiedInput(objects, generation, request)
    report(f"cloud-transcribe.begin bytes={size} seconds={request.duration:.1f}")
    started = clock()
    transcript = engine.transcribe_windows(source.windows(
        lambda count: report(f"cloud-transcribe.progress bytes={count} of={size}")))
    transcribe_seconds = clock() - started
    source.verify()

    document = {
        "schema": OUTPUT_SCHEMA,
        "requestID": request.request_id,
        "sha256": request.sha256,
        "byteCount": request.byte_count,
        "durationSeconds": request.duration,
        "cues": _validated_cues(transcript, request),
        "counters": {
            "audioSeconds": transcript.duration,
            "transcribeSeconds": round(transcribe_seconds, 3),
            "peakMemoryBytes": _peak_memory_bytes(),
        },
        "modelHashes": dict(sorted(transcript.model_hashes.items())),
        "imageDigest": image_digest or None,
    }
    encoded = json.dumps(document, sort_keys=True, separators=(",", ":"),
                         ensure_ascii=False, allow_nan=False).encode("utf-8")
    if len(encoded) > MAX_OUTPUT_BYTES:
        raise JobRejected("output_too_large")
    objects.write(objects.output_name, encoded)
    report(f"cloud-transcribe.done cues={len(document['cues'])}")
    return document


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None, **options) -> int:
    """Run the job; print one identifier-style error code and exit 2 on rejection."""
    try:
        run(sys.argv[1:] if argv is None else argv, os.environ if env is None else env, **options)
    except (JobRejected, RuntimeRejected, ValueError, OSError) as error:
        code = str(error)
        print(f"error: {code if _ERROR_CODE.fullmatch(code) else 'transcribe_job_failed'}",
              flush=True)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
