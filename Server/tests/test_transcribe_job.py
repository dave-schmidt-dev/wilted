"""Offline checks for the cloud transcription job, using fake GCS transports.

Run as a script with ``--container-run <sample.raw>`` inside the built
transcription image: it serves the fixture from a loopback fake GCS, runs the
image's real entrypoint module against it with the real model, and checks the
written document. That mode is driven by tests/test-cloud-server.sh.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import runpy
import sys
import threading
import unittest
import urllib.error
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from Server import transcribe_job
from Server.cues import TimedToken, build_cues
from Server.runtime import MODEL_SHA256
from Server.speech import SAMPLE_RATE, SpeechTranscript
from Server.transcribe_job import (
    MAX_INPUT_BYTES, WINDOW_BYTES, JobRejected, PinnedObjects, main, parse_request,
)


BUCKET = "wilted-transcribe-test"
REQUEST_ID = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
IMAGE_DIGEST = "sha256:" + "a" * 64
TOKEN = "fake-access-token"
INPUT_NAME = f"in/{REQUEST_ID}.raw"
OUTPUT_NAME = f"out/{REQUEST_ID}.json"
TOKEN_PATH = "/computeMetadata/v1/instance/service-accounts/default/token"


def _pcm(seconds: int) -> bytes:
    count = seconds * SAMPLE_RATE * 2
    return (bytes(range(250)) * (count // 250 + 1))[:count]


def _argv(data: bytes, *, sha256: str | None = None, byte_count: int | None = None) -> list[str]:
    count = len(data) if byte_count is None else byte_count
    return [REQUEST_ID, sha256 or hashlib.sha256(data).hexdigest(), str(count),
            f"{count / (SAMPLE_RATE * 2):.6f}"]


def _env(**extra: str) -> dict[str, str]:
    return {"WILTED_TRANSCRIBE_BUCKET": BUCKET, "WILTED_IMAGE_DIGEST": IMAGE_DIGEST, **extra}


class FakeEngine:
    """Consumes every window like the real engine and emits one cue per window."""

    def __init__(self) -> None:
        self.windows: list[tuple[int, int]] = []

    def transcribe_windows(self, windows, *, progress=None) -> SpeechTranscript:
        end = 0
        tokens: list[TimedToken] = []
        for offset, pcm in windows:
            self.windows.append((offset, len(pcm)))
            end = offset + len(pcm) // 2
            start = offset / SAMPLE_RATE
            tokens.append(TimedToken(f"window{len(tokens)}", start, start + 0.4))
        duration = end / SAMPLE_RATE
        cues = build_cues(tokens, duration)
        return SpeechTranscript(duration, tuple(tokens), tuple(cues),
                                " ".join(cue.text for cue in cues), dict(MODEL_SHA256))


class FakeTransport:
    """Dict-backed GCS stand-in that records every call."""

    def __init__(self, objects: dict[str, bytes], *, reported_size: int | None = None) -> None:
        self.objects = dict(objects)
        self.reported_size = reported_size
        self.reads: list[tuple[str, int, int]] = []
        self.writes: list[tuple[str, bytes, str]] = []
        self.buckets: set[str] = set()

    def stat(self, bucket: str, name: str) -> tuple[int, str]:
        self.buckets.add(bucket)
        size = len(self.objects[name])
        return (size if self.reported_size is None else self.reported_size), "7"

    def read_range(self, bucket: str, name: str, generation: str, start: int, length: int) -> bytes:
        self.buckets.add(bucket)
        assert generation == "7"
        self.reads.append((name, start, length))
        return self.objects[name][start:start + length]

    def write(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        self.buckets.add(bucket)
        self.writes.append((name, data, content_type))


class FakeGcsBackend:
    """Pure request handler for the token and JSON-API shapes the job uses."""

    def __init__(self, bucket: str, objects: dict[str, bytes]) -> None:
        self.bucket = bucket
        self.objects = dict(objects)
        self.log: list[tuple[str, str]] = []

    def handle(self, method: str, url: str, headers: dict[str, str], body: bytes | None) -> tuple[int, bytes]:
        headers = {key.lower(): value for key, value in headers.items()}
        parts = urllib.parse.urlsplit(url)
        query = urllib.parse.parse_qs(parts.query)
        if parts.path == TOKEN_PATH:
            if headers.get("metadata-flavor") != "Google":
                return 403, b"{}"
            self.log.append(("TOKEN", ""))
            return 200, json.dumps({"access_token": TOKEN, "expires_in": 3599,
                                    "token_type": "Bearer"}).encode()
        if headers.get("authorization") != f"Bearer {TOKEN}":
            return 401, b"{}"
        if method == "POST":
            if parts.path != f"/upload/storage/v1/b/{self.bucket}/o":
                return 404, b"{}"
            name = query["name"][0]
            self.objects[name] = body or b""
            self.log.append(("WRITE", name))
            return 200, json.dumps({"name": name}).encode()
        match = re.fullmatch(r"/storage/v1/b/([^/]+)/o/(.+)", parts.path)
        if method != "GET" or match is None or match.group(1) != self.bucket:
            return 404, b"{}"
        name = urllib.parse.unquote(match.group(2))
        if name not in self.objects:
            return 404, b"{}"
        data = self.objects[name]
        if query.get("alt") != ["media"]:
            self.log.append(("STAT", name))
            return 200, json.dumps({"size": str(len(data)), "generation": "1"}).encode()
        window = re.fullmatch(r"bytes=(\d+)-(\d+)", headers.get("range", ""))
        if window is None or query.get("generation") != ["1"]:
            return 400, b"{}"
        self.log.append(("READ", name))
        return 206, data[int(window.group(1)):int(window.group(2)) + 1]


class _Response:
    def __init__(self, status: int, body: bytes) -> None:
        self.status, self._body = status, body

    def __enter__(self) -> "_Response":
        return self

    def __exit__(self, *exc) -> None:
        pass

    def read(self) -> bytes:
        return self._body


class FakeOpener:
    """In-process stand-in for the urllib opener; needs no socket."""

    def __init__(self, backend: FakeGcsBackend) -> None:
        self.backend = backend

    def open(self, request, timeout=None) -> _Response:
        status, body = self.backend.handle(request.get_method(), request.full_url,
                                           dict(request.header_items()), request.data)
        if status >= 400:
            raise urllib.error.HTTPError(request.full_url, status, "fake", {}, io.BytesIO(body))
        return _Response(status, body)


class FakeGcsServer:
    """Loopback HTTP server around the backend, for the container run."""

    def __init__(self, bucket: str, objects: dict[str, bytes]) -> None:
        self.backend = FakeGcsBackend(bucket, objects)
        backend = self.backend

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:
                pass

            def _serve(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length) if length else None
                status, payload = backend.handle(self.command, self.path, dict(self.headers.items()), body)
                self.send_response(status)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            do_GET = do_POST = _serve

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self._server.server_address[1]}"

    @property
    def objects(self) -> dict[str, bytes]:
        return self.backend.objects

    @property
    def log(self) -> list[tuple[str, str]]:
        return self.backend.log

    def __enter__(self) -> "FakeGcsServer":
        self._thread.start()
        return self

    def __exit__(self, *exc) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=5)


class TranscribeJobTests(unittest.TestCase):
    def _run(self, data: bytes, argv: list[str], *, transport: FakeTransport | None = None,
             env: dict[str, str] | None = None) -> tuple[int, FakeTransport, FakeEngine]:
        transport = transport or FakeTransport({INPUT_NAME: data})
        engine = FakeEngine()
        status = main(argv, _env() if env is None else env, transport=transport, engine_factory=lambda _path: engine,
                      report=lambda _line: None)
        return status, transport, engine

    def test_job_reads_in_35_second_windows_and_writes_ordered_cues(self) -> None:
        data = _pcm(75)
        status, transport, engine = self._run(data, _argv(data))
        self.assertEqual(status, 0)
        self.assertEqual(transport.buckets, {BUCKET})
        self.assertEqual(engine.windows, [(0, WINDOW_BYTES), (35 * SAMPLE_RATE, WINDOW_BYTES),
                                          (70 * SAMPLE_RATE, 5 * SAMPLE_RATE * 2)])
        self.assertEqual([name for name, _, _ in transport.reads], [INPUT_NAME] * 3)
        self.assertEqual([length for _, _, length in transport.reads],
                         [WINDOW_BYTES, WINDOW_BYTES, 5 * SAMPLE_RATE * 2])
        self.assertEqual(len(transport.writes), 1)
        name, body, content_type = transport.writes[0]
        self.assertEqual((name, content_type), (OUTPUT_NAME, "application/json"))
        document = json.loads(body)
        self.assertEqual([cue["id"] for cue in document["cues"]], [0, 1, 2])
        self.assertEqual([cue["text"] for cue in document["cues"]], ["window0", "window1", "window2"])
        starts = [cue["start"] for cue in document["cues"]]
        self.assertEqual(starts, sorted(starts))
        self.assertEqual(document["requestID"], REQUEST_ID)
        self.assertEqual(document["sha256"], hashlib.sha256(data).hexdigest())
        self.assertEqual(document["imageDigest"], IMAGE_DIGEST)
        self.assertEqual(document["modelHashes"], dict(sorted(MODEL_SHA256.items())))
        counters = document["counters"]
        self.assertEqual(counters["audioSeconds"], 75.0)
        self.assertGreaterEqual(counters["transcribeSeconds"], 0)
        self.assertGreater(counters["peakMemoryBytes"], 0)

    def test_hash_mismatch_writes_nothing(self) -> None:
        data = _pcm(40)
        status, transport, _ = self._run(data, _argv(data, sha256="0" * 64))
        self.assertEqual(status, 2)
        self.assertEqual(transport.writes, [])

    def test_object_that_changed_size_writes_nothing(self) -> None:
        data = _pcm(40)
        transport = FakeTransport({INPUT_NAME: data}, reported_size=len(data) + 2)
        status, transport, engine = self._run(data, _argv(data), transport=transport)
        self.assertEqual(status, 2)
        self.assertEqual((transport.reads, transport.writes, engine.windows), ([], [], []))

    def test_oversized_object_is_refused_before_any_read(self) -> None:
        data = _pcm(5)
        transport = FakeTransport({INPUT_NAME: data}, reported_size=MAX_INPUT_BYTES + 2)
        status, transport, engine = self._run(data, _argv(data), transport=transport)
        self.assertEqual(status, 2)
        self.assertEqual((transport.reads, transport.writes, engine.windows), ([], [], []))

    def test_oversized_byte_count_is_refused_before_any_call(self) -> None:
        data = _pcm(5)
        status, transport, _ = self._run(data, _argv(data, byte_count=MAX_INPUT_BYTES + 2))
        self.assertEqual(status, 2)
        self.assertEqual((transport.buckets, transport.reads, transport.writes), (set(), [], []))

    def test_four_hours_of_audio_is_the_largest_accepted_request(self) -> None:
        cap = MAX_INPUT_BYTES
        self.assertEqual(cap, 4 * 3600 * SAMPLE_RATE * 2)
        request = parse_request([REQUEST_ID, "a" * 64, str(cap), f"{cap / 32000:.6f}"])
        self.assertEqual(request.byte_count, cap)
        with self.assertRaisesRegex(JobRejected, "byte_count_too_large"):
            parse_request([REQUEST_ID, "a" * 64, str(cap + 2), f"{(cap + 2) / 32000:.6f}"])

    def test_paths_outside_the_pinned_names_are_refused(self) -> None:
        transport = FakeTransport({INPUT_NAME: _pcm(5), "secrets/key.raw": b"x" * 64})
        objects = PinnedObjects(transport, BUCKET, REQUEST_ID)
        for name in ("secrets/key.raw", f"in/{REQUEST_ID}.json", f"out/{REQUEST_ID}.raw",
                     f"in/../in/{REQUEST_ID}.raw", "in/other-request-0001.raw"):
            with self.subTest(name=name):
                with self.assertRaisesRegex(JobRejected, "object_path_rejected"):
                    objects.stat(name)
                with self.assertRaisesRegex(JobRejected, "object_path_rejected"):
                    objects.read_range(name, "7", 0, 2)
        with self.assertRaisesRegex(JobRejected, "object_path_rejected"):
            objects.write(INPUT_NAME, b"{}")
        with self.assertRaisesRegex(JobRejected, "object_path_rejected"):
            objects.write("out/other-request-0001.json", b"{}")
        self.assertEqual((transport.reads, transport.writes), ([], []))

    def test_request_ids_that_could_escape_in_or_out_are_refused(self) -> None:
        data = _pcm(5)
        for bad in ("../secrets/key", "a/b/c/d/e/f/g/h", "in/../x1234567", "short", "x" * 65,
                    "id with spaces", ""):
            with self.subTest(request_id=bad):
                status, transport, _ = self._run(data, [bad, *_argv(data)[1:]])
                self.assertEqual(status, 2)
                self.assertEqual((transport.buckets, transport.writes), (set(), []))

    def test_bucket_must_be_pinned_by_the_environment(self) -> None:
        data = _pcm(5)
        for env in ({}, {"WILTED_TRANSCRIBE_BUCKET": "UPPER_case"},
                    {"WILTED_TRANSCRIBE_BUCKET": "../other"}):
            with self.subTest(env=env):
                status, transport, _ = self._run(data, _argv(data), env=env)
                self.assertEqual((status, transport.buckets, transport.writes), (2, set(), []))

    def test_malformed_arguments_are_refused(self) -> None:
        data = _pcm(5)
        good = _argv(data)
        cases = [good[:3], [good[0], "ABC", good[2], good[3]], [good[0], good[1], "-2", good[3]],
                 [good[0], good[1], "5", good[3]], [good[0], good[1], good[2], "nan"],
                 [good[0], good[1], good[2], "999"], [good[0], good[1], "0", "0"]]
        for argv in cases:
            with self.subTest(argv=argv):
                status, transport, _ = self._run(data, argv)
                self.assertEqual((status, transport.buckets, transport.writes), (2, set(), []))

    def test_invalid_image_digest_is_refused(self) -> None:
        data = _pcm(5)
        status, transport, _ = self._run(data, _argv(data), env=_env(WILTED_IMAGE_DIGEST="latest"))
        self.assertEqual((status, transport.writes), (2, []))

    def test_missing_image_digest_is_recorded_as_null(self) -> None:
        data = _pcm(5)
        env = {"WILTED_TRANSCRIBE_BUCKET": BUCKET}
        status, transport, _ = self._run(data, _argv(data), env=env)
        self.assertEqual(status, 0)
        self.assertIsNone(json.loads(transport.writes[0][1])["imageDigest"])


class HttpTransportTests(unittest.TestCase):
    def _transport(self, backend: FakeGcsBackend, **options) -> transcribe_job.HttpTransport:
        return transcribe_job.HttpTransport(
            storage="http://127.0.0.1:1", metadata="http://127.0.0.1:1",
            opener=FakeOpener(backend), sleep=lambda _seconds: None, **options)

    def test_http_transport_round_trip_uses_token_and_pinned_names(self) -> None:
        data = _pcm(40)
        backend = FakeGcsBackend(BUCKET, {INPUT_NAME: data})
        engine = FakeEngine()
        status = main(_argv(data), _env(), transport=self._transport(backend),
                      engine_factory=lambda _path: engine, report=lambda _line: None)
        self.assertEqual(status, 0)
        document = json.loads(backend.objects[OUTPUT_NAME])
        self.assertEqual([cue["id"] for cue in document["cues"]], [0, 1])
        self.assertEqual(engine.windows, [(0, WINDOW_BYTES), (35 * SAMPLE_RATE, 5 * SAMPLE_RATE * 2)])
        self.assertEqual(backend.log, [("TOKEN", ""), ("STAT", INPUT_NAME), ("READ", INPUT_NAME),
                                       ("READ", INPUT_NAME), ("WRITE", OUTPUT_NAME)])

    def test_http_hash_mismatch_writes_nothing(self) -> None:
        data = _pcm(40)
        backend = FakeGcsBackend(BUCKET, {INPUT_NAME: data})
        status = main(_argv(data, sha256="f" * 64), _env(), transport=self._transport(backend),
                      engine_factory=lambda _path: FakeEngine(), report=lambda _line: None)
        self.assertEqual(status, 2)
        self.assertNotIn(OUTPUT_NAME, backend.objects)
        self.assertNotIn("WRITE", [kind for kind, _ in backend.log])

    def test_missing_input_object_fails_without_output(self) -> None:
        data = _pcm(5)
        backend = FakeGcsBackend(BUCKET, {})
        status = main(_argv(data), _env(), transport=self._transport(backend),
                      engine_factory=lambda _path: FakeEngine(), report=lambda _line: None)
        self.assertEqual((status, backend.objects), (2, {}))

    def test_token_is_reused_until_it_nears_expiry(self) -> None:
        backend = FakeGcsBackend(BUCKET, {INPUT_NAME: _pcm(5)})
        now = [0.0]
        transport = self._transport(backend, clock=lambda: now[0])
        transport.stat(BUCKET, INPUT_NAME)
        transport.stat(BUCKET, INPUT_NAME)
        now[0] = 3600.0
        transport.stat(BUCKET, INPUT_NAME)
        self.assertEqual([kind for kind, _ in backend.log].count("TOKEN"), 2)

    def test_transient_server_errors_are_retried_then_reported(self) -> None:
        backend = FakeGcsBackend(BUCKET, {INPUT_NAME: _pcm(5)})
        failures = [503, 503]
        real = backend.handle

        def flaky(method, url, headers, body):
            if failures and TOKEN_PATH not in url:
                return failures.pop(), b"{}"
            return real(method, url, headers, body)

        backend.handle = flaky
        self.assertEqual(self._transport(backend).stat(BUCKET, INPUT_NAME)[0], len(_pcm(5)))
        failures[:] = [503, 503, 503]
        with self.assertRaisesRegex(transcribe_job.TransportError, "http_503"):
            self._transport(backend).stat(BUCKET, INPUT_NAME)

    def test_endpoint_overrides_must_be_loopback(self) -> None:
        data = _pcm(5)
        for key in ("WILTED_GCS_ENDPOINT", "WILTED_METADATA_ENDPOINT"):
            for value in ("https://storage.example.com", "http://169.254.169.254", "http://evil.test"):
                with self.subTest(key=key, value=value):
                    status = main(_argv(data), _env(**{key: value}),
                                  engine_factory=lambda _path: FakeEngine(), report=lambda _line: None)
                    self.assertEqual(status, 2)

    def test_redirects_are_not_followed(self) -> None:
        handler = transcribe_job._NoRedirect()
        self.assertIsNone(handler.redirect_request(None, None, 302, "Found", {}, "http://evil.test"))


def _container_run(sample: Path) -> int:
    """Run the image's entrypoint module on the fixture against a loopback fake GCS."""
    data = sample.read_bytes()
    argv = _argv(data)
    with FakeGcsServer(BUCKET, {INPUT_NAME: data}) as server:
        os.environ.update(_env(WILTED_GCS_ENDPOINT=server.url, WILTED_METADATA_ENDPOINT=server.url,
                               WILTED_MODEL_DIR="/model"))
        sys.argv = ["Server.transcribe_job", *argv]
        sys.modules.pop("Server.transcribe_job", None)
        try:
            runpy.run_module("Server.transcribe_job", run_name="__main__")
            status = 0
        except SystemExit as stop:
            status = stop.code if isinstance(stop.code, int) else 1
        output = server.objects.get(OUTPUT_NAME)
        log = list(server.log)
    if status != 0 or output is None:
        print(f"error: entrypoint status={status}", flush=True)
        return 1
    document = json.loads(output)
    cues = document["cues"]
    text = " ".join(cue["text"] for cue in cues).casefold()
    problems = []
    if [cue["id"] for cue in cues] != list(range(len(cues))) or not cues:
        problems.append("cue ids are not ordered from zero")
    if "blue mountain coffee" not in text:
        problems.append("expected phrase missing")
    if document["modelHashes"] != dict(sorted(MODEL_SHA256.items())):
        problems.append("model hashes differ")
    if document["imageDigest"] != IMAGE_DIGEST or document["sha256"] != argv[1]:
        problems.append("provenance fields differ")
    if document["counters"]["audioSeconds"] <= 0 or document["counters"]["peakMemoryBytes"] <= 0:
        problems.append("counters missing")
    if [kind for kind, _ in log if kind == "WRITE"] != ["WRITE"] or ("WRITE", OUTPUT_NAME) not in log:
        problems.append("output was not written exactly once")
    if problems:
        print("error: " + "; ".join(problems), flush=True)
        return 1
    print(f"cloud-transcribe.job.passed network=none cues={len(cues)}", flush=True)
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--container-run":
        raise SystemExit(_container_run(Path(sys.argv[2])))
    unittest.main()
