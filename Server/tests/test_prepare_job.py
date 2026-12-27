"""Offline tests for the unattended prepare job: claim, fetch, transcribe, record."""

from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch
from urllib.error import HTTPError
from urllib.parse import quote

from Server import ffmpeg, labeller_reply, prepare_job, prepare_render, transcribe_job
from Server.cues import TimedToken, build_cues, cue_digest
from Server.enclosure_fetch import EnclosureFetcher, FetchedEnclosure
from Server.prepare_job import PrepareRequest, main, parse_prepare_request
from Server.public_fetch import FetchRejected
from Server.speech import SAMPLE_RATE, SpeechTranscript
from Server.transcribe_job import ObjectExists, TransportError


BUCKET = "wilted-transcribe-test"
REQUEST_ID = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
IMAGE_DIGEST = "sha256:" + "a" * 64
EXECUTION = "wilted-prepare-first"
CLAIM = f"prep/{REQUEST_ID}/claim"
STATUS = f"prep/{REQUEST_ID}/status.json"
RESULT = f"prep/{REQUEST_ID}/result.json"
REQUEST = f"req/{REQUEST_ID}.json"
MARKER = "MARKER7f3a9"
ADDRESS = f"https://media.example.org/audio/episode.mp3?token={MARKER}"


def _pcm(seconds: float) -> bytes:
    return b"\0\0" * int(seconds * SAMPLE_RATE)


def _request(address: str = ADDRESS, audio_seconds: float = 5.0) -> bytes:
    return json.dumps({
        "schema": 1, "enclosureAddress": address, "audioSeconds": audio_seconds,
        "tokenBudget": 8192, "options": {},
    }).encode("utf-8")


def _env(execution: str = EXECUTION, **extra: str) -> dict[str, str]:
    return {"WILTED_TRANSCRIBE_BUCKET": BUCKET, "WILTED_IMAGE_DIGEST": IMAGE_DIGEST,
            "CLOUD_RUN_EXECUTION": execution, "WILTED_MODEL_DIR": "/model", **extra}


def _synchsafe(value: int) -> bytes:
    return bytes(((value >> 21) & 0x7F, (value >> 14) & 0x7F,
                  (value >> 7) & 0x7F, value & 0x7F))


def _chapter_tag() -> bytes:
    title = b"\x03Intro"
    title_frame = b"TIT2" + _synchsafe(len(title)) + b"\0\0" + title
    body = b"intro\0" + (1000).to_bytes(4, "big") + b"\xff" * 12 + title_frame
    frame = b"CHAP" + _synchsafe(len(body)) + b"\0\0" + body
    return b"ID3" + bytes((4, 0, 0)) + _synchsafe(len(frame)) + frame + b"audio"


def _is_running(pid: int) -> bool:
    """False once the process ended; a zombie nobody reaps in a container counts as ended."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    with contextlib.suppress(OSError):
        return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] != "Z"
    return True


class FakeStorage:
    """In-memory GCS stand-in with create-only semantics."""

    def __init__(self, objects: dict[str, bytes] | None = None) -> None:
        self.objects = dict(objects or {})
        self.generations = {name: "1" for name in self.objects}
        self.events: list[tuple[object, ...]] = []
        self.next_generation = 2
        self.on_stream_read = None

    def _missing(self) -> None:
        raise TransportError("http_404")

    def stat(self, bucket: str, name: str) -> tuple[int, str]:
        self.events.append(("stat", name))
        if name not in self.objects:
            self._missing()
        return len(self.objects[name]), self.generations[name]

    def read_range(self, bucket: str, name: str, generation: str, start: int, length: int) -> bytes:
        self.events.append(("read_range", name, start, length))
        if name not in self.objects:
            self._missing()
        return self.objects[name][start:start + length]

    def stream_read(self, bucket: str, name: str, generation: str, length: int, sink) -> None:
        self.events.append(("stream_read", name))
        if name not in self.objects:
            self._missing()
        data = self.objects[name]
        if len(data) != length:
            raise TransportError("gcs_read_short")
        callback, self.on_stream_read = self.on_stream_read, None
        if callback is not None:
            callback()
        sink.write(data)

    def write(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        payload = bytes(data)
        self.events.append(("write", name, payload))
        self.objects[name] = payload
        self.generations[name] = str(self.next_generation)
        self.next_generation += 1

    def create(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        payload = bytes(data)
        self.events.append(("create", name, payload))
        if name in self.objects:
            raise ObjectExists("object_exists")
        self.objects[name] = payload
        self.generations[name] = str(self.next_generation)
        self.next_generation += 1

    def delete(self, bucket: str, name: str) -> bool:
        self.events.append(("delete", name))
        existed = name in self.objects
        self.objects.pop(name, None)
        self.generations.pop(name, None)
        return existed

    def stream_create(self, bucket: str, name: str, source, length: int,
                      content_type: str) -> None:
        self.events.append(("stream_create", name, length, content_type))
        if name in self.objects:
            raise ObjectExists("object_exists")
        payload = source.read()
        if len(payload) != length:
            raise TransportError("gcs_read_short")
        self.objects[name] = bytes(payload)
        self.generations[name] = str(self.next_generation)
        self.next_generation += 1


class FakeEngine:
    def transcribe_windows(self, windows, *, progress=None) -> SpeechTranscript:
        end_samples = 0
        for offset, pcm in windows:
            end_samples = max(end_samples, offset + len(pcm) // 2)
        duration = end_samples / SAMPLE_RATE
        tokens = [TimedToken("spoken", 0.0, duration)]
        cues = build_cues(tokens, duration)
        return SpeechTranscript(duration, tuple(tokens), tuple(cues), "spoken", {"model": "hash"})


def fake_build_cues(segments):
    return [
        {"id": index, "start": round(float(segment.start_s), 3),
         "end": round(float(segment.end_s), 3), "text": str(segment.text).strip()}
        for index, segment in enumerate(segments)
    ]


def fake_serialize_cues(cues):
    payload = json.dumps([dict(cue) for cue in cues], sort_keys=True, separators=(",", ":"),
                         ensure_ascii=False, allow_nan=False).encode("utf-8")
    return payload, hashlib.sha256(payload).hexdigest()


def fake_save_store(records):
    def save(store_directory, source_hash, image_digest, segments, execution):
        records.append({
            "store_directory": str(store_directory), "source_hash": source_hash,
            "image_digest": image_digest,
            "segments": [(segment.text, segment.start_s, segment.end_s) for segment in segments],
            "execution": execution,
        })
    return save


def fake_run_child(records=None, *, changed=False):
    def run(request, child_environment, timeout_seconds, work_dir):
        if records is not None:
            records.append({"request": request, "env": child_environment,
                            "timeout": timeout_seconds, "work_dir": str(work_dir)})
        audio_path = request["audioPath"]
        if changed:
            audio_path = request["outputPath"]
            Path(audio_path).write_bytes(b"rendered audio bytes")
        answer = {
            "ok": True, "protocolVersion": 2, "durationSeconds": 5.0, "timing": "aligned",
            "cues": [], "text": "", "languageCode": None,
            "audioPath": audio_path, "audioChanged": bool(changed),
            "adSegments": [], "keepIntervals": [], "removedSeconds": 0.0,
            "silenceTrims": [], "report": {"outcome": "cut" if changed else "disabled",
                                           "rawNominations": [], "audit": None},
        }
        return 0, json.dumps(answer).encode("utf-8")
    return run


def render_patches(records: list | None = None, *, changed: bool = False):
    records = [] if records is None else records
    return (
        patch.object(prepare_render, "_build_cues", fake_build_cues),
        patch.object(prepare_render, "_serialize_cues", fake_serialize_cues),
        patch.object(prepare_render, "_save_store", fake_save_store(records)),
        patch.object(prepare_render, "_run_child", fake_run_child(records, changed=changed)),
        # Fake audio cannot be probed; a long answer leaves the transcript's length in force.
        patch.object(prepare_job.media_shims, "measure_duration", lambda _path: 86_400.0),
    )


class FakeDownload:
    def __init__(self, body: bytes = b"ID3\x04\x00\x00\x00\x00\x00\x00audio",
                 failure: BaseException | None = None) -> None:
        self.body = body
        self.failure = failure
        self.calls: list[str] = []

    def fetch(self, address: str, destination: Path) -> FetchedEnclosure:
        self.calls.append(address)
        if self.failure is not None:
            raise self.failure
        destination.write_bytes(self.body)
        return FetchedEnclosure(hashlib.sha256(self.body).hexdigest(), len(self.body),
                                "audio/mpeg")


class FakeFetchResponse:
    def __init__(self, status: int, headers: tuple[tuple[str, str], ...], body: bytes,
                 *, on_read=None) -> None:
        self.status = status
        self.headers = headers
        self.body = body
        self.connected_ip = "93.184.216.34"
        self.tls_verified = True
        self.position = 0
        self.on_read = on_read

    def read(self, size: int) -> bytes:
        if self.on_read is not None:
            self.on_read()
        part = self.body[self.position:self.position + size]
        self.position += len(part)
        return part

    def close(self) -> None:
        pass


class FakeFetchTransport:
    def __init__(self, *responses: FakeFetchResponse) -> None:
        self.responses = list(responses)

    def open(self, **kwargs) -> FakeFetchResponse:
        return self.responses.pop(0)


class FixedResolver:
    def resolve(self, hostname: str, *, timeout: float) -> list[str]:
        return ["93.184.216.34"]


class CloudOpenerReply:
    def __init__(self, status: int, body: bytes = b"{}") -> None:
        self.status = status
        self.body = body

    def __enter__(self):
        return self

    def __exit__(self, *_arguments) -> None:
        pass

    def read(self) -> bytes:
        return self.body


class CloudOpener:
    """Minimal JSON-API stand-in for the real HttpTransport create/delete calls."""

    def __init__(self) -> None:
        self.requests: list[tuple[str, str]] = []
        self.created = False
        self.deleted = 0

    def open(self, request, timeout=None):
        method, url = request.get_method(), request.full_url
        self.requests.append((method, url))
        if "/computeMetadata/" in url:
            return CloudOpenerReply(200, b'{"access_token":"fixture-token","expires_in":3600}')
        if method == "POST":
            if self.created:
                raise HTTPError(url, 412, "exists", {}, io.BytesIO(b"{}"))
            self.created = True
            return CloudOpenerReply(200)
        if method == "DELETE":
            self.deleted += 1
            if self.deleted > 1:
                raise HTTPError(url, 404, "missing", {}, io.BytesIO(b"{}"))
            return CloudOpenerReply(204)
        return CloudOpenerReply(404)


class PrepareJobTests(unittest.TestCase):
    def _run(self, storage: FakeStorage, fetcher, *, env: dict[str, str] | None = None,
             argv: list[str] | None = None, pcm_seconds: float | None = None) -> tuple[int, str, str]:
        stdout, stderr = io.StringIO(), io.StringIO()
        patches = []
        if pcm_seconds is not None:
            data = _pcm(pcm_seconds)
            patches.append(patch.object(
                prepare_job.ffmpeg, "iter_pcm_windows",
                lambda path, media_type: iter([(0, data)])))
        all_patches = [*render_patches(), *patches]
        with redirect_stdout(stdout), redirect_stderr(stderr):
            for context in all_patches:
                context.start()
            try:
                status = main(argv or ["prepare", REQUEST_ID], env or _env(), transport=storage,
                              fetcher=fetcher, engine_factory=lambda _path: FakeEngine())
            finally:
                for context in reversed(all_patches):
                    context.stop()
        return status, stdout.getvalue(), stderr.getvalue()

    def test_success_claims_transcribes_chapters_and_updates_each_stage(self) -> None:
        body = _chapter_tag()
        pcm_seconds = 5.0
        storage = FakeStorage({REQUEST: _request(audio_seconds=pcm_seconds)})
        fetcher = FakeDownload(body)
        status, _out, _err = self._run(storage, fetcher, pcm_seconds=pcm_seconds)
        self.assertEqual(status, 0)
        self.assertEqual(fetcher.calls, [ADDRESS])
        self.assertEqual(storage.objects[CLAIM], EXECUTION.encode())
        self.assertNotIn(REQUEST, storage.objects)
        self.assertEqual(storage.events[0][:2], ("create", CLAIM))
        delete_index = next(index for index, event in enumerate(storage.events)
                            if event[:2] == ("delete", REQUEST))
        download_index = next(index for index, event in enumerate(storage.events)
                              if event[:2] == ("write", STATUS)
                              and json.loads(event[2])["stage"] == "downloading")
        self.assertLess(delete_index, download_index)

        stages = [json.loads(event[2])["stage"] for event in storage.events
                  if event[:2] == ("write", STATUS)]
        self.assertEqual(stages, ["request", "downloading", "chapters", "transcribing", "finishing"])
        self.assertEqual(storage.events[-1][:2], ("create", RESULT))
        document = json.loads(storage.objects[RESULT])
        self.assertTrue(document["ok"])
        self.assertEqual(document["requestID"], REQUEST_ID)
        self.assertEqual(document["sourceSHA256"], hashlib.sha256(body).hexdigest())
        self.assertEqual(document["byteCount"], len(body))
        self.assertEqual(document["audioSeconds"], 5.0)
        self.assertEqual(document["chapters"], [{"startSeconds": 1.0, "title": "Intro"}])
        self.assertEqual(document["cueDigest"], cue_digest(document["cues"]))
        self.assertEqual(document["modelHashes"], {"model": "hash"})
        self.assertEqual(document["imageDigest"], IMAGE_DIGEST)
        self.assertEqual(document["ads"], {
            "outcome": "off", "failure": None, "breaks": [], "rejected": []})
        self.assertEqual(document["spelling"], {
            "requested": False, "replies": [], "failures": []})
        self.assertEqual(document["usage"], [])
        self.assertEqual(document["unansweredRequests"], 0)
        self.assertEqual(document["model"], "gemini-helium")

    def test_duplicate_or_discarded_claim_exits_without_downloading(self) -> None:
        for claim_value, execution in ((b"discarded", EXECUTION),
                                       (b"wilted-prepare-first", "wilted-prepare-second")):
            with self.subTest(claim=claim_value):
                storage = FakeStorage({REQUEST: _request(), CLAIM: claim_value})
                before = dict(storage.objects)
                fetcher = FakeDownload()
                status, out, err = self._run(
                    storage, fetcher, env=_env(execution=execution))
                self.assertEqual(status, 0)
                self.assertEqual((out, err), ("", ""))
                self.assertEqual(fetcher.calls, [])
                self.assertEqual(storage.objects, before)
                self.assertEqual([event[0] for event in storage.events],
                                 ["create", "stat", "read_range"])

    def test_claim_retried_after_a_lost_reply_still_belongs_to_this_run(self) -> None:
        storage = FakeStorage({REQUEST: _request(audio_seconds=2.0), CLAIM: EXECUTION.encode()})
        fetcher = FakeDownload()
        status, _out, _err = self._run(storage, fetcher, pcm_seconds=2.0)
        self.assertEqual(status, 0)
        self.assertEqual(len(fetcher.calls), 1)
        self.assertTrue(json.loads(storage.objects[RESULT])["ok"])

    def test_a_failed_status_write_does_not_stop_the_run(self) -> None:
        class NoStatus(FakeStorage):
            def write(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
                if name == STATUS:
                    raise TransportError("http_503")
                super().write(bucket, name, data, content_type)

        storage = NoStatus({REQUEST: _request(audio_seconds=2.0)})
        status, _out, _err = self._run(storage, FakeDownload(), pcm_seconds=2.0)
        self.assertEqual(status, 0)
        self.assertTrue(json.loads(storage.objects[RESULT])["ok"])

    def test_a_lost_reply_to_the_result_write_keeps_the_good_result(self) -> None:
        class LostReply(FakeStorage):
            lost = False

            def create(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
                super().create(bucket, name, data, content_type)
                if name == RESULT and not self.lost:
                    self.lost = True
                    raise TransportError("http_503")

        storage = LostReply({REQUEST: _request(audio_seconds=2.0)})
        self._run(storage, FakeDownload(), pcm_seconds=2.0)
        self.assertTrue(storage.lost)
        self.assertTrue(json.loads(storage.objects[RESULT])["ok"])

    def test_the_last_cue_never_ends_after_the_audio(self) -> None:
        duration = 2_852_170 / SAMPLE_RATE  # 178.260625 s rounds up to 178.261
        with patch.object(prepare_render, "_build_cues", fake_build_cues), \
                patch.object(prepare_render, "_serialize_cues", fake_serialize_cues):
            cues = prepare_render.labeller_transcript(
                [{"id": 0, "start": 0.0, "end": duration, "text": "ad"}], duration).cues
        self.assertEqual(cues[0]["end"], 178.26)
        self.assertLessEqual(cues[0]["end"], duration)
        reply = labeller_reply.parse_reply(json.dumps({"breaks": [{
            "startSegment": 0, "endSegment": 0, "kind": "sponsor", "label": "must-cut",
        }]}), cues, duration)
        self.assertEqual(reply.rejected, ())
        self.assertEqual(reply.breaks[0].end_seconds, 178.26)

    def test_stopping_the_child_also_stops_what_it_started(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            marker = Path(temporary) / "pid"

            class Hangs:
                def transcribe_windows(self, _windows):
                    grandchild = subprocess.Popen(["sleep", "60"])
                    marker.write_text(str(grandchild.pid))
                    grandchild.wait()

            with self.assertRaisesRegex(prepare_job.JobRejected, "transcription_timeout"):
                prepare_job._transcribe_in_child(
                    Path(temporary) / "none.mp3", Path(temporary), 5.0, lambda _path: Hangs(), 2.0)
            grandchild = int(marker.read_text())
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and _is_running(grandchild):
                time.sleep(0.05)
            self.assertFalse(_is_running(grandchild))

    def test_duplicate_between_claim_and_read_does_not_disturb_winner(self) -> None:
        pcm_seconds = 2.0
        storage = FakeStorage({REQUEST: _request(audio_seconds=pcm_seconds)})
        outer_fetch = FakeDownload()
        inner = {}

        def duplicate() -> None:
            inner_storage = storage
            inner_fetch = FakeDownload()
            inner["status"], _, _ = self._run(
                inner_storage, inner_fetch,
                env=_env(execution="wilted-prepare-second"), pcm_seconds=pcm_seconds)
            inner["fetch"] = inner_fetch

        storage.on_stream_read = duplicate
        status, _out, _err = self._run(storage, outer_fetch, pcm_seconds=pcm_seconds)
        self.assertEqual(status, 0)
        self.assertEqual(inner["status"], 0)
        self.assertEqual(inner["fetch"].calls, [])
        self.assertEqual(len(outer_fetch.calls), 1)
        self.assertEqual(storage.objects[CLAIM], EXECUTION.encode())
        self.assertEqual(json.loads(storage.objects[RESULT])["ok"], True)
        result_writes = [event for event in storage.events
                         if event[:2] == ("create", RESULT)]
        self.assertEqual(len(result_writes), 1)

    def test_download_failures_write_only_their_fixed_identifier(self) -> None:
        now = [0.0]

        def advance() -> None:
            now[0] += 700.0

        def ok(body: bytes = b"ID3\x04\x00\x00\x00\x00\x00\x00audio",
               headers: tuple[tuple[str, str], ...] | None = None,
               on_read=None) -> FakeFetchResponse:
            return FakeFetchResponse(
                200, headers or (("content-type", "audio/mpeg"),
                                 ("content-length", str(len(body)))), body, on_read=on_read)

        redirects = [FakeFetchResponse(302, (("location", "/next.mp3?token=x"),), b"")
                     for _ in range(11)]
        cases = (
            ("oversize", ok(headers=(("content-type", "audio/mpeg"),
                                     ("content-length", "1000"))), 64, 10, "response_too_large"),
            ("streamed-oversize", ok(body=b"ID3" + b"x" * 100,
                                     headers=(("content-type", "audio/mpeg"),)), 64, 10,
             "response_too_large"),
            ("over-long-redirects", redirects[0], 250 * 1024 * 1024, 10, "redirect_rejected"),
            ("slow", ok(on_read=advance), 250 * 1024 * 1024, 10, "deadline_exceeded"),
            ("non-mp3", FakeFetchResponse(200, (("content-type", "audio/mp4"),
                                                ("content-length", "4")), b"data"),
             250 * 1024 * 1024, 10, "unsupported_media_type"),
            ("forbidden", FakeFetchResponse(403, (("content-length", "0"),), b""),
             250 * 1024 * 1024, 10, "http_status_rejected"),
        )
        for name, response, max_bytes, max_redirects, expected in cases:
            with self.subTest(name=name):
                storage = FakeStorage({REQUEST: _request()})
                if name == "over-long-redirects":
                    transport = FakeFetchTransport(*redirects)
                else:
                    transport = FakeFetchTransport(response)
                fetcher = EnclosureFetcher(
                    resolver=FixedResolver(), transport=transport, clock=lambda: now[0],
                    max_bytes=max_bytes, max_redirects=max_redirects)
                status, out, err = self._run(storage, fetcher)
                self.assertEqual(status, 2)
                self.assertNotIn(REQUEST, storage.objects)
                document = json.loads(storage.objects[RESULT])
                self.assertEqual(document, {"schema": 1, "ok": False, "failure": expected})
                stored = b"".join(storage.objects.values())
                for leaked in (MARKER.encode(), b"media.example.org", b"episode.mp3"):
                    self.assertNotIn(leaked, stored)
                    self.assertNotIn(leaked.decode(), out + err)
                stored_status = json.loads(storage.objects[STATUS])
                self.assertEqual(stored_status["stage"], "downloading")

    def test_audio_longer_than_stated_stops_as_longer_than_stated(self) -> None:
        storage = FakeStorage({REQUEST: _request(audio_seconds=2.0)})
        status, out, err = self._run(storage, FakeDownload(), pcm_seconds=5.0)
        self.assertEqual(status, 2)
        document = json.loads(storage.objects[RESULT])
        self.assertEqual(document, {"schema": 1, "ok": False, "failure": "longer-than-stated"})
        self.assertNotIn("media.example.org", out + err)
        self.assertNotIn(REQUEST, storage.objects)

    def test_address_marker_never_appears_in_output_or_stored_objects(self) -> None:
        body = b"ID3\x04\x00\x00\x00\x00\x00\x00audio"
        response = FakeFetchResponse(200, (("content-type", "audio/mpeg"),
                                           ("content-length", str(len(body)))), body)
        fetcher = EnclosureFetcher(resolver=FixedResolver(),
                                   transport=FakeFetchTransport(response))
        storage = FakeStorage({REQUEST: _request(audio_seconds=2.0)})
        status, out, err = self._run(storage, fetcher, pcm_seconds=2.0)
        self.assertEqual(status, 0)
        self.assertNotIn(MARKER, out + err)
        self.assertNotIn("media.example.org", out + err)
        self.assertNotIn("episode.mp3", out + err)
        self.assertNotIn(REQUEST, storage.objects)
        for name, value in storage.objects.items():
            self.assertNotIn(MARKER, name)
            self.assertNotIn(MARKER.encode(), value)
            self.assertNotIn(b"media.example.org", value)
            self.assertNotIn(b"episode.mp3", value)
        with self.assertRaises(FetchRejected) as caught:
            EnclosureFetcher(resolver=FixedResolver(),
                             transport=FakeFetchTransport()).fetch(
                f"http://media.example.org/audio/episode.mp3?token={MARKER}",
                Path("/nonexistent") / "out.mp3")
        self.assertNotIn(MARKER, str(caught.exception))

    def test_entrypoint_ignores_loopback_hooks_and_accepts_legacy_arguments(self) -> None:
        pcm_seconds = 1.0
        raw = _pcm(pcm_seconds)
        storage = FakeStorage({REQUEST: _request(audio_seconds=pcm_seconds)})
        env = _env(WILTED_GCS_ENDPOINT="http://127.0.0.1:1",
                   WILTED_METADATA_ENDPOINT="http://127.0.0.1:1")
        render = list(render_patches())
        with patch.object(prepare_render, "PrepareTransport", return_value=storage) as constructor, \
                patch.object(prepare_job.ffmpeg, "iter_pcm_windows",
                             lambda path, media_type: iter([(0, _pcm(pcm_seconds))])), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            for context in render:
                context.start()
            try:
                status = main(["prepare", REQUEST_ID], env, fetcher=FakeDownload(),
                              engine_factory=lambda _path: FakeEngine())
            finally:
                for context in reversed(render):
                    context.stop()
        self.assertEqual(status, 0)
        constructor.assert_called_once_with()

        legacy_storage = FakeStorage({f"in/{REQUEST_ID}.raw": raw})
        argv = [REQUEST_ID, hashlib.sha256(raw).hexdigest(), str(len(raw)),
                f"{len(raw) / 32000:.6f}"]
        with patch.object(transcribe_job, "HttpTransport", return_value=legacy_storage) as legacy, \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            status = main(argv, env, engine_factory=lambda _path: FakeEngine())
        self.assertEqual(status, 0)
        legacy.assert_called_once_with(storage=transcribe_job.DEFAULT_STORAGE,
                                       metadata=transcribe_job.DEFAULT_METADATA)
        self.assertIn(f"out/{REQUEST_ID}.json", legacy_storage.objects)

    def test_http_transport_create_uses_generation_zero_and_delete(self) -> None:
        opener = CloudOpener()
        transport = transcribe_job.HttpTransport(
            storage="http://127.0.0.1:1", metadata="http://127.0.0.1:1",
            opener=opener, sleep=lambda _seconds: None)
        transport.create(BUCKET, CLAIM, b"wilted-prepare-first", "text/plain")
        with self.assertRaises(ObjectExists):
            transport.create(BUCKET, CLAIM, b"wilted-prepare-second", "text/plain")
        uploads = [url for method, url in opener.requests if method == "POST"]
        self.assertEqual(len(uploads), 2)
        self.assertTrue(all("ifGenerationMatch=0" in url and quote(CLAIM, safe="") in url
                            for url in uploads))
        self.assertTrue(transport.delete(BUCKET, CLAIM))
        self.assertFalse(transport.delete(BUCKET, CLAIM))
        deletes = [url for method, url in opener.requests if method == "DELETE"]
        self.assertTrue(all(url.endswith(quote(CLAIM, safe="")) for url in deletes))

    def test_parse_request_rejects_wrong_schema_and_unknown_fields(self) -> None:
        parsed = parse_prepare_request(_request(audio_seconds=3.0))
        self.assertEqual(parsed, PrepareRequest(ADDRESS, 3.0, 8192, {}))
        for raw in (b"{}", _request().replace(b'"schema": 1', b'"schema": 2'),
                    _request().replace(b'"audioSeconds"', b'"reservedAudioSeconds"')):
            with self.subTest(raw=raw), self.assertRaisesRegex(
                    prepare_job.JobRejected, "request_invalid"):
                parse_prepare_request(raw)

    def test_options_allow_only_valid_prompt_headers(self) -> None:
        header = "Instructions\nTRANSCRIPT:\n"
        options = {"adPromptHeader": header, "spellingPromptHeader": header,
                   "labellerPromptVersion": "v1", "removeSelfPromotion": True,
                   "evenOutVoiceLoudness": False, "episodeTitle": "Title",
                   "episodeNotes": "Notes"}
        valid = prepare_job.parse_prepare_request(json.dumps({
            "schema": 1, "enclosureAddress": ADDRESS, "audioSeconds": 5.0,
            "tokenBudget": 8192, "options": options,
        }).encode())
        self.assertEqual(valid.options, options)
        for bad_options in ({"other": header}, {"adPromptHeader": 1},
                            {"adPromptHeader": None}, {"adPromptHeader": "missing suffix"},
                            {"spellingPromptHeader": "x" * 32_768},
                            {"adPromptHeader": header + "x" * 32_768},
                            {"adPromptHeader": header},
                            {"labellerPromptVersion": "v1"},
                            {"adPromptHeader": header, "labellerPromptVersion": ""},
                            {"adPromptHeader": header, "labellerPromptVersion": "V1"},
                            {"adPromptHeader": header, "labellerPromptVersion": "a" * 65},
                            {"removeSelfPromotion": 1},
                            {"evenOutVoiceLoudness": "true"},
                            {"episodeTitle": "x" * 4097},
                            {"episodeNotes": "x" * 32_769}):
            with self.subTest(options=list(bad_options)):
                raw = json.dumps({
                    "schema": 1, "enclosureAddress": ADDRESS, "audioSeconds": 5.0,
                    "tokenBudget": 8192, "options": bad_options,
                }).encode()
                with self.assertRaisesRegex(prepare_job.JobRejected, "request_invalid"):
                    parse_prepare_request(raw)

    def test_request_size_limit_is_512_kib(self) -> None:
        self.assertEqual(prepare_job.MAX_REQUEST_BYTES, 512 * 1024)


class RenderBudgetTests(unittest.TestCase):
    def test_render_reuses_only_unused_time_within_job_envelope(self) -> None:
        self.assertEqual([prepare_job.job_envelope_seconds(s) for s in (600.0, 3600.0, 9852.0, 14400.0)],
                         [2160, 3360, 6070, 8040])
        for reserved, measured, t_el, j_el, expected in (
            (600.0, 600.0, 0.0, 0.0, 420.0), (600.0, 600.04, 0.0, 0.0, 420.0),
            (3600.0, 1200.0, 0.0, 0.0, 540.0), (9852.0, 9852.0, 0.0, 0.0, 2270.4),
            (14400.0, 14400.0, 0.0, 0.0, 3180.0), (9852.0, 9852.0, 3000.0, 3200.0, 1869.2),
            (9852.0, 9852.0, 4000.0, 4100.0, 1285.2),
        ):
            actual = prepare_job.render_timeout_seconds(
                reserved_audio_seconds=reserved, measured_audio_seconds=measured,
                transcription_elapsed_seconds=t_el, job_elapsed_seconds=j_el)
            self.assertAlmostEqual(actual, expected, places=6)
        for reserved in (600.0, 3600.0, 9852.0, 14400.0):
            env_s = prepare_job.job_envelope_seconds(reserved)
            clamped = prepare_job.render_timeout_seconds(
                reserved_audio_seconds=reserved, measured_audio_seconds=reserved,
                transcription_elapsed_seconds=0.0, job_elapsed_seconds=env_s - 230.0)
            self.assertAlmostEqual(clamped, 50.0, places=6)
            for elapsed in (env_s - 180.0, env_s - 100.0):
                with self.assertRaisesRegex(prepare_render.RenderRejected, "render_timeout"):
                    prepare_job.render_timeout_seconds(
                        reserved_audio_seconds=reserved, measured_audio_seconds=reserved,
                        transcription_elapsed_seconds=0.0, job_elapsed_seconds=elapsed)

    def test_run_clocks_before_claim_and_around_transcription(self) -> None:
        def drive(claim_dt: float, stt_dt: float, post_dt: float):
            now, records = [1000.0], []
            storage = FakeStorage({REQUEST: _request(audio_seconds=600.0)})
            real_create = storage.create

            def create(bucket, name, data, content_type):
                if name == CLAIM:
                    now[0] += claim_dt
                return real_create(bucket, name, data, content_type)

            def fake_stt(*_args):
                now[0] += stt_dt
                return {"ok": True, "durationSeconds": 600.0,
                        "cues": [{"start": 0.0, "end": 2.0, "text": "hi"}],
                        "modelHashes": {"model": "hash"}}

            def fake_ai(*_args, **_kwargs):
                now[0] += post_dt
                return {"ads": {"outcome": "off", "failure": None, "breaks": [], "rejected": []},
                        "spelling": {"requested": False, "replies": [], "failures": []}}

            storage.create = create  # type: ignore[method-assign]
            with contextlib.ExitStack() as stack:
                for p in (*render_patches(records),
                          patch.object(prepare_job, "_transcribe_in_child", fake_stt),
                          patch.object(prepare_job.gemini, "analyze_episode", fake_ai)):
                    stack.enter_context(p)
                res = prepare_job.run(["prepare", REQUEST_ID], _env(), transport=storage,
                                      fetcher=FakeDownload(), clock=lambda: now[0], report=lambda _: None)
            return res, storage, records

        res, _storage, records = drive(20.0, 570.0, 10.0)
        self.assertTrue(res["ok"])
        self.assertAlmostEqual(records[1]["timeout"], 390.0, places=6)
        exhausted, storage, records = drive(1900.0, 80.0, 0.0)
        self.assertEqual(exhausted, {"schema": 1, "ok": False, "failure": "render_timeout"})
        self.assertEqual(records, [])
        self.assertNotIn(f"prep/{REQUEST_ID}/ready.mp3", storage.objects)


def _container_run(sample: Path) -> int:
    """Prepare a real MP3 in the job image with the pinned model and no network."""
    pcm = sample.read_bytes()
    seconds = len(pcm) / 2 / SAMPLE_RATE
    encoded = subprocess.run(
        [str(ffmpeg.executable()), "-nostdin", "-hide_banner", "-loglevel", "error",
         "-f", "s16le", "-ar", str(SAMPLE_RATE), "-ac", "1", "-i", "pipe:0",
         "-f", "mp3", "-b:a", "64k", "pipe:1"],
        input=pcm, stdout=subprocess.PIPE, check=True, timeout=60).stdout
    storage = FakeStorage({REQUEST: _request(audio_seconds=seconds + 1.0)})
    status = main(["prepare", REQUEST_ID], _env(TMPDIR=os.environ["TMPDIR"]),
                  transport=storage, fetcher=FakeDownload(encoded))
    document = json.loads(storage.objects.get(RESULT, b"{}"))
    text = " ".join(cue["text"] for cue in document.get("cues", ())).casefold()
    if status != 0 or document.get("ok") is not True or "blue mountain coffee" not in text:
        print(f"error: prepare status={status} failure={document.get('failure')}", flush=True)
        return 1
    ready = storage.objects.get(f"prep/{REQUEST_ID}/ready.mp3")
    output = document.get("output") or {}
    worker = document.get("worker") or {}
    if (document["sourceSHA256"] != hashlib.sha256(encoded).hexdigest()
            or abs(document["audioSeconds"] - seconds) > 0.2 or REQUEST in storage.objects
            or ready != encoded or output.get("changed") is not False
            or output.get("byteCount") != len(encoded)
            or output.get("sha256") != hashlib.sha256(encoded).hexdigest()
            or "audioPath" in worker):
        print("error: prepare result fields differ", flush=True)
        return 1
    if not _check_word_list_and_glossary():
        return 1
    print(f"cloud-prepare.job.passed network=none cues={len(document['cues'])}", flush=True)
    return 0


def _check_word_list_and_glossary() -> bool:
    words = Path("/usr/share/dict/words")
    if not words.is_file() or hashlib.sha256(words.read_bytes()).hexdigest() != (
            "be41ad97963bf8dabedd5871d5d691596175269d540956b0f9965a885c2bbab9"):
        print("error: the image word list is missing or differs", flush=True)
        return False
    if "/worker" not in sys.path:
        sys.path.insert(0, "/worker")
    from wilted_worker.glossary import polish_with_notes
    # Without the word list the headline would capitalize "force" and "platforms".
    notes = "Host: Leo Laporte\nWe use NASA systems.\nWill Force Online Platforms"
    cues = [{"startSeconds": 0.0, "endSeconds": 2.0,
             "text": "leo laporte talks about nasa. they force online platforms."}]
    polished = polish_with_notes({"episodeTitle": "Test", "episodeNotes": notes}, cues)
    expected = "Leo Laporte talks about NASA. they force online platforms."
    if polished[0]["text"] != expected:
        print(f"error: glossary fixture produced {polished[0]['text']!r}", flush=True)
        return False
    return True


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--container-run":
        raise SystemExit(_container_run(Path(sys.argv[2])))
    unittest.main(verbosity=2)
