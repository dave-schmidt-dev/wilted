"""Offline tests for rendering, output validation and ready.mp3 publication."""

from __future__ import annotations

import hashlib
import io
import json
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import contextmanager, redirect_stdout
from pathlib import Path
from unittest.mock import patch

from Server import prepare_job, prepare_render
from Server.cues import cue_digest
from Server.tests import test_prepare_job as base
from Server.transcribe_job import ObjectExists, TransportError


HEADER = "AD PROMPT\nTRANSCRIPT:\n"
CUES = [
    {"id": 0, "start": 0.0, "end": 2.0, "text": "Hello there."},
    {"id": 1, "start": 2.0, "end": 4.0, "text": "Second line."},
]
ZERO = prepare_render.ZERO_IMAGE_DIGEST
@contextmanager
def build_patches(build=base.fake_build_cues, serialize=base.fake_serialize_cues):
    with patch.object(prepare_render, "_build_cues", build), \
            patch.object(prepare_render, "_serialize_cues", serialize):
        yield
def make_transcript(cues=CUES):
    with build_patches():
        return prepare_render.labeller_transcript(cues, 4.0)
def options(**extra):
    result = {"adPromptHeader": HEADER, "labellerPromptVersion": "v1"}
    result.update(extra)
    return result
class RequestTests(unittest.TestCase):
    def test_digest_matches_server_cues_canonical_bytes(self) -> None:
        transcript = make_transcript()
        self.assertEqual(transcript.digest, cue_digest(transcript.cues))
        self.assertEqual(transcript.cues, CUES)
    def test_checked_outcome_builds_the_cut_request(self) -> None:
        transcript = make_transcript()
        ads = {"outcome": "checked", "breaks": [{
            "kind": "sponsor", "label": "must-cut", "advertisers": ["Sponsor"],
            "startCue": 0, "endCue": 1, "startSeconds": 0.0, "endSeconds": 4.0,
        }], "rejected": []}
        request = prepare_render.build_worker_request(
            source=Path("/work/source.mp3"), output_path=Path("/work/prepared.mp3"),
            work_dir=Path("/work/render"), store_directory=Path("/work/store"),
            source_sha256="a" * 64, image_digest=ZERO,
            options=options(removeSelfPromotion=True, evenOutVoiceLoudness=True,
                            episodeTitle="Title", episodeNotes="Notes"),
            ads=ads, transcript=transcript)
        self.assertEqual(request["protocolVersion"], 2)
        self.assertEqual(request["audioPath"], "/work/source.mp3")
        self.assertEqual(request["outputPath"], "/work/prepared.mp3")
        self.assertEqual(request["workDir"], "/work/render")
        self.assertEqual(request["transcriptPolicy"], "alwaysTranscribe")
        self.assertTrue(request["allowSpeechToText"])
        self.assertEqual(request["sourceHash"], "a" * 64)
        self.assertEqual(request["alignedTranscriptModel"], "cloud-parakeet-0.6b-v3-int8")
        self.assertEqual(request["cloudTranscript"], {
            "bucket": "wilted-transcription-worker", "job": "wilted-transcription",
            "region": "us-central1", "project": "wilted-transcription",
            "imageDigest": ZERO, "storeDirectory": "/work/store"})
        self.assertEqual(request["adStage"], "cut")
        self.assertTrue(request["removeAds"])
        self.assertEqual(request["labelledBreaks"], [{
            "start": 0.0, "end": 4.0, "kind": "sponsor", "label": "must-cut",
            "advertisers": ["Sponsor"]}])
        self.assertEqual(request["labellerCuesDigest"], transcript.digest)
        self.assertEqual(request["labellerProvider"], "google")
        self.assertEqual(request["labellerModelID"], "gemini-helium")
        self.assertEqual(request["labellerLevel"], "low")
        self.assertEqual(request["labellerPromptVersion"], "v1")
        self.assertTrue(request["removeSelfPromotion"])
        self.assertTrue(request["evenOutVoiceLoudness"])
        self.assertEqual(request["episodeTitle"], "Title")
        self.assertEqual(request["episodeNotes"], "Notes")
    def test_empty_accepted_breaks_still_use_the_cut_request(self) -> None:
        request = prepare_render.build_worker_request(
            source=Path("/work/a.mp3"), output_path=Path("/work/b.mp3"),
            work_dir=Path("/work/w"), store_directory=Path("/work/s"),
            source_sha256="b" * 64, image_digest=ZERO, options=options(),
            ads={"outcome": "checked", "breaks": [], "rejected": []},
            transcript=make_transcript())
        self.assertEqual(request["adStage"], "cut")
        self.assertEqual(request["labelledBreaks"], [])
        self.assertNotIn("evenOutVoiceLoudness", request)
        self.assertNotIn("removeSelfPromotion", request)
    def test_off_and_not_sent_requests_keep_optional_leveling(self) -> None:
        for leveling in (False, True):
            with self.subTest(leveling=leveling):
                request = prepare_render.build_worker_request(
                    source=Path("/a/source.mp3"), output_path=Path("/a/out.mp3"),
                    work_dir=Path("/a/work"), store_directory=Path("/a/store"),
                    source_sha256="c" * 64, image_digest=ZERO,
                    options=options(evenOutVoiceLoudness=leveling),
                    ads={"outcome": "off", "breaks": [], "rejected": []},
                    transcript=make_transcript())
                self.assertFalse(request["removeAds"])
                self.assertNotIn("adStage", request)
                self.assertNotIn("labelledBreaks", request)
                self.assertNotIn("labellerCuesDigest", request)
                self.assertNotIn("removeSelfPromotion", request)
                self.assertEqual("evenOutVoiceLoudness" in request, leveling)
    def test_failed_ad_check_is_never_levelled(self) -> None:
        request = prepare_render.build_worker_request(
            source=Path("/a/source.mp3"), output_path=Path("/a/out.mp3"),
            work_dir=Path("/a/work"), store_directory=Path("/a/store"),
            source_sha256="d" * 64, image_digest=ZERO,
            options=options(evenOutVoiceLoudness=True),
            ads={"outcome": "failed", "failure": "temporary", "breaks": [], "rejected": []},
            transcript=make_transcript())
        self.assertFalse(request["removeAds"])
        self.assertNotIn("adStage", request)
        self.assertNotIn("evenOutVoiceLoudness", request)
class SegmentTests(unittest.TestCase):
    def test_a_row_with_no_length_after_clamping_is_dropped(self) -> None:
        duration = 178.240625
        rows = prepare_render.aligned_segments([
            {"start": 0.0, "end": 2.0, "text": "kept"},
            {"start": 3.0, "end": 3.0, "text": "untimed"},
            {"start": 178.24, "end": duration, "text": "clamped away"},
        ], duration)
        self.assertEqual([row.text for row in rows], ["kept"])
        for empty in ([], [{"start": 1.0, "end": 1.0004, "text": "rounded away"}]):
            with self.assertRaisesRegex(prepare_render.RenderRejected, "render_failed"):
                prepare_render.aligned_segments(empty, duration)


class RenderTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="wilted-render-test-")
        self.root = Path(self.temporary.name)
        self.source = self.root / "source.mp3"
        self.body = b"ID3\x04\x00\x00\x00\x00\x00\x00source audio bytes"
        self.source.write_bytes(self.body)
        self.work = self.root / "work"
    def tearDown(self) -> None:
        self.temporary.cleanup()
    def _render(self, *, ads=None, options=None, child=None, store_records=None,
                timeout=None, transcript=None, source_byte_count=None, audio_seconds=120.0):
        records = [] if store_records is None else store_records
        calls = []
        if child is None:
            def child(request, child_environment, timeout_seconds, work_dir):
                calls.append((request, child_environment, timeout_seconds, str(work_dir)))
                answer = {
                    "ok": True, "audioPath": request["audioPath"], "audioChanged": False,
                    "labellerCuesPath": "/tmp/labeller-cues.json",
                    "nested": {"audioPath": "/tmp/secret.mp3", "value": 1},
                }
                return 0, json.dumps(answer).encode()
        with patch.object(prepare_render, "_save_store", base.fake_save_store(records)), \
                patch.object(prepare_render, "_run_child", child):
            rendered = prepare_render.render_worker(
                source=self.source, source_sha256=hashlib.sha256(self.body).hexdigest(),
                source_byte_count=len(self.body) if source_byte_count is None else source_byte_count,
                audio_seconds=audio_seconds, options=options or {},
                ads=ads or {"outcome": "off", "breaks": [], "rejected": []},
                transcript=transcript or make_transcript(), execution="exec-1",
                image_digest=ZERO, env={"PATH": "/bin", "PYTHONPATH": "/p",
                                        "TMPDIR": str(self.root), "LANG": "C"},
                work_root=self.work, timeout_seconds=timeout)
        return rendered, records, calls
    def test_seeds_store_and_scrubs_paths_from_worker_answer(self) -> None:
        rendered, records, calls = self._render()
        self.assertEqual(rendered.sha256, hashlib.sha256(self.body).hexdigest())
        self.assertEqual(rendered.byte_count, len(self.body))
        self.assertFalse(rendered.changed)
        self.assertEqual(rendered.path, self.source)
        self.assertEqual(len(records), 1)
        store = records[0]
        self.assertEqual(store["source_hash"], hashlib.sha256(self.body).hexdigest())
        self.assertEqual(store["image_digest"], ZERO)
        self.assertEqual(store["execution"], {"executionName": "exec-1"})
        self.assertEqual(store["segments"], [
            ("Hello there.", 0.0, 2.0), ("Second line.", 2.0, 4.0)])
        self.assertEqual(calls[0][3], str(self.work / "render-work"))
        self.assertEqual(calls[0][2], 312.0)
        env = calls[0][1]
        self.assertEqual(set(env), {"PATH", "PYTHONPATH", "TMPDIR",
                                    "PYTHONDONTWRITEBYTECODE", "LANG"})
        self.assertEqual(env["PYTHONDONTWRITEBYTECODE"], "1")
        self.assertNotIn("audioPath", rendered.worker)
        self.assertNotIn("labellerCuesPath", rendered.worker)
        self.assertNotIn("audioPath", rendered.worker["nested"])
        self.assertEqual(rendered.worker["nested"]["value"], 1)
    def test_timeout_override_is_injectable(self) -> None:
        _rendered, _records, calls = self._render(timeout=7.5)
        self.assertEqual(calls[0][2], 7.5)
    def test_changed_audio_must_be_the_exact_requested_output(self) -> None:
        def child(request, _env, _timeout, _work_dir):
            Path(request["outputPath"]).write_bytes(b"ID3 rendered output")
            return 0, json.dumps({
                "ok": True, "audioPath": request["outputPath"], "audioChanged": True,
            }).encode()
        rendered, _records, _calls = self._render(
            ads={"outcome": "checked", "breaks": [], "rejected": []},
            options=options(), child=child)
        self.assertTrue(rendered.changed)
        self.assertEqual(rendered.path, self.work / "prepared.mp3")
        self.assertEqual(rendered.byte_count, len(b"ID3 rendered output"))
        self.assertEqual(rendered.sha256,
                         hashlib.sha256(b"ID3 rendered output").hexdigest())
    def test_changed_audio_with_another_path_is_render_failed(self) -> None:
        def child(request, _env, _timeout, _work_dir):
            Path(request["outputPath"]).write_bytes(b"ID3 rendered output")
            return 0, json.dumps({
                "ok": True, "audioPath": "/somewhere/else.mp3", "audioChanged": True,
            }).encode()
        with self.assertRaisesRegex(prepare_render.RenderRejected, "render_failed"):
            self._render(options=options(), child=child)
    def test_unchanged_audio_publishes_the_original_bytes(self) -> None:
        def child(request, _env, _timeout, _work_dir):
            return 0, json.dumps({
                "ok": True, "audioPath": "/ignored/path.mp3", "audioChanged": False,
            }).encode()
        rendered, _records, _calls = self._render(child=child)
        self.assertEqual(rendered.path, self.source)
        self.assertEqual(rendered.sha256, hashlib.sha256(self.body).hexdigest())
        self.assertFalse(rendered.changed)
    def test_output_size_limit_follows_the_source_and_the_length(self) -> None:
        def writes(size):
            def child(request, _env, _timeout, _work_dir):
                with Path(request["outputPath"]).open("wb") as stream:
                    stream.truncate(size)
                return 0, json.dumps({
                    "ok": True, "audioPath": request["outputPath"], "audioChanged": True,
                }).encode()
            return child

        # Ten minutes of 64 kbit/s stereo is 4.8 MB; the worker re-encodes it at 128 kbit/s.
        rendered, _records, _calls = self._render(
            source_byte_count=4_800_000, audio_seconds=600.0, child=writes(9_600_000))
        self.assertEqual(rendered.byte_count, 9_600_000)
        # By length: 600 * 20,000 + 1 MB. By source: 40 MB * 5 / 4 + 1 MB.
        for source_bytes, limit in ((4_800_000, 13_000_000), (40_000_000, 51_000_000)):
            with self.subTest(source_bytes=source_bytes):
                self._render(source_byte_count=source_bytes, audio_seconds=600.0,
                             child=writes(limit))
                with self.assertRaisesRegex(prepare_render.RenderRejected, "output_too_large"):
                    self._render(source_byte_count=source_bytes, audio_seconds=600.0,
                                 child=writes(limit + 1))
        with patch.object(prepare_render, "MAX_INPUT_BYTES", 2_000_000):
            with self.assertRaisesRegex(prepare_render.RenderRejected, "output_too_large"):
                self._render(source_byte_count=4_800_000, audio_seconds=600.0,
                             child=writes(2_000_001))

    def test_empty_output_is_render_failed(self) -> None:
        def child(request, _env, _timeout, _work_dir):
            Path(request["outputPath"]).write_bytes(b"")
            return 0, json.dumps({
                "ok": True, "audioPath": request["outputPath"], "audioChanged": True,
            }).encode()
        with self.assertRaisesRegex(prepare_render.RenderRejected, "render_failed"):
            self._render(child=child)
    def test_worker_failure_keeps_its_valid_code_and_drops_its_message(self) -> None:
        for code, expected in (("cut-render-failed", "cut-render-failed"),
                               ("Bad Code!", "render_failed"),
                               (None, "render_failed")):
            with self.subTest(code=code):
                def child(_request, _env, _timeout, _work_dir, code=code):
                    answer = {"ok": False, "message": "/secret/path failed"}
                    if code is not None:
                        answer["code"] = code
                    return 1, json.dumps(answer).encode()
                with self.assertRaises(prepare_render.RenderRejected) as caught:
                    self._render(child=child)
                self.assertEqual(str(caught.exception), expected)
                self.assertNotIn("/secret/path", str(caught.exception))
    def test_unparseable_or_nonzero_ok_answer_is_render_failed(self) -> None:
        cases = (
            lambda _r, _e, _t, _w: (1, b"not json"),
            lambda _r, _e, _t, _w: (1, b'{"ok": true}'),
            lambda _r, _e, _t, _w: (0, b'{"ok": true, "audioChanged": NaN}'),
        )
        for child in cases:
            with self.subTest(child=child):
                with self.assertRaisesRegex(prepare_render.RenderRejected, "render_failed"):
                    self._render(child=child)
    def test_store_failure_never_runs_the_child(self) -> None:
        calls = []
        def child(*_args):
            calls.append(1)
            return 0, b"{}"
        with patch.object(prepare_render, "_save_store",
                          side_effect=OSError("store failed")):
            with patch.object(prepare_render, "_run_child", child):
                with self.assertRaisesRegex(prepare_render.RenderRejected, "render_failed"):
                    prepare_render.render_worker(
                        source=self.source, source_sha256="a" * 64,
                        source_byte_count=len(self.body), audio_seconds=10.0,
                        options={}, ads={"outcome": "off"}, transcript=make_transcript(),
                        execution="e", image_digest="", env={"TMPDIR": str(self.root)},
                        work_root=self.work)
        self.assertEqual(calls, [])

    def test_non_positive_or_non_finite_timeout_never_runs_child(self) -> None:
        calls = []
        for bad, expected in ((0.0, "render_timeout"), (-5.0, "render_timeout"),
                              (float("nan"), "render_failed")):
            with self.subTest(bad=bad), \
                    patch.object(prepare_render, "_save_store", side_effect=lambda *_a: calls.append("store")), \
                    patch.object(prepare_render, "_run_child", side_effect=lambda *_a: calls.append("child")):
                with self.assertRaisesRegex(prepare_render.RenderRejected, expected):
                    prepare_render.render_worker(
                        source=self.source, source_sha256="a" * 64,
                        source_byte_count=len(self.body), audio_seconds=10.0,
                        options={}, ads={"outcome": "off"}, transcript=make_transcript(),
                        execution="e", image_digest="", env={"TMPDIR": str(self.root)},
                        work_root=self.work, timeout_seconds=bad)
        self.assertEqual(calls, [])

    def test_loudness_timeout_fallback_preserves_cut_and_uncut_bytes_and_reason(self) -> None:
        cut_bytes = b"ID3 pre-level ad-cut audio"

        def cut_fallback(request, _env, _timeout, _work_dir):
            Path(request["outputPath"]).write_bytes(cut_bytes)
            return 0, json.dumps({
                "ok": True, "audioPath": request["outputPath"], "audioChanged": True,
                "audioLoudnessSkippedReason": "loudness-timeout",
                "keepIntervals": [{"startSeconds": 0.0, "endSeconds": 10.0, "outputStartSeconds": 0.0}],
                "cues": [{"startSeconds": 0.0, "endSeconds": 2.0, "text": "kept"}],
            }).encode()

        rendered, _records, _calls = self._render(
            ads={"outcome": "checked", "breaks": [], "rejected": []},
            options=options(evenOutVoiceLoudness=True), child=cut_fallback)
        self.assertTrue(rendered.changed)
        self.assertEqual(rendered.path, self.work / "prepared.mp3")
        self.assertEqual(rendered.sha256, hashlib.sha256(cut_bytes).hexdigest())
        self.assertEqual(rendered.worker["audioLoudnessSkippedReason"], "loudness-timeout")
        self.assertNotIn("audioLoudness", rendered.worker)

        def uncut_fallback(request, _env, _timeout, _work_dir):
            return 0, json.dumps({
                "ok": True, "audioPath": request["audioPath"], "audioChanged": False,
                "audioLoudnessSkippedReason": "loudness-timeout",
                "keepIntervals": [], "cues": [],
            }).encode()

        uncut, _records, _calls = self._render(
            options=options(evenOutVoiceLoudness=True), child=uncut_fallback)
        self.assertFalse(uncut.changed)
        self.assertEqual(uncut.path, self.source)
        self.assertEqual(uncut.sha256, hashlib.sha256(self.body).hexdigest())
        self.assertEqual(uncut.worker["audioLoudnessSkippedReason"], "loudness-timeout")

    def test_required_cut_timeout_from_child_fails_render(self) -> None:
        def timed_out(_request, _env, _timeout, _work_dir):
            return 1, json.dumps({
                "ok": False, "code": "cut-render-timeout", "message": "ffmpeg exceeded its limit",
            }).encode()

        with self.assertRaisesRegex(prepare_render.RenderRejected, "cut-render-timeout"):
            self._render(
                ads={"outcome": "checked", "breaks": [], "rejected": []},
                options=options(), child=timed_out)
class ChildRunnerTests(unittest.TestCase):
    def test_real_child_timeout_kills_the_process_group(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-child-test-") as temporary:
            root = Path(temporary)
            pid_file = root / "child.pid"
            script = root / "worker.py"
            script.write_text(
                "import subprocess, sys, time\n"
                "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])\n"
                f"open({str(pid_file)!r}, 'w').write(str(child.pid))\n"
                "time.sleep(60)\n", encoding="utf-8")
            with patch.object(prepare_render, "WORKER_PATH", script):
                started = time.monotonic()
                # Long enough for the emulated container to start Python on a busy host.
                with self.assertRaisesRegex(prepare_render.RenderRejected, "render_timeout"):
                    prepare_render._run_child({"x": 1}, {"PATH": "/usr/bin:/bin"},
                                              5.0, root / "work")
                self.assertLess(time.monotonic() - started, 20.0)
            child_pid = int(pid_file.read_text(encoding="utf-8"))
            deadline = time.monotonic() + 2.0
            while time.monotonic() < deadline and base._is_running(child_pid):
                time.sleep(0.05)
            self.assertFalse(base._is_running(child_pid),
                             "the worker's child outlived render_timeout")

    def test_stdout_over_limit_is_refused(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-child-test-") as temporary:
            root = Path(temporary)
            script = root / "worker.py"
            script.write_text("import sys\nsys.stdout.write('x' * 200)\n", encoding="utf-8")
            with patch.object(prepare_render, "WORKER_PATH", script), \
                    patch.object(prepare_render, "MAX_CHILD_BYTES", 64):
                with self.assertRaisesRegex(prepare_render.RenderRejected, "render_failed"):
                    prepare_render._run_child({}, {"PATH": "/usr/bin:/bin"}, 5.0, root)
            self.assertEqual(list(root.glob("worker-stdout-*")), [])

    def test_private_deadline_passes_only_via_argv_not_env_or_request(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-child-argv-") as temporary:
            root = Path(temporary)
            work = root / "work"
            script = root / "worker.py"
            script.write_text(
                "import json, os, sys\n"
                "req = json.loads(sys.stdin.read())\n"
                "json.dump({'ok': True, 'argv': sys.argv[1:], 'env': list(os.environ), 'req': req}, sys.stdout)\n",
                encoding="utf-8")
            with patch.object(prepare_render, "WORKER_PATH", script):
                before = time.monotonic()
                code, data = prepare_render._run_child(
                    {"protocolVersion": 2, "evenOutVoiceLoudness": True},
                    {"PATH": "/usr/bin:/bin", "TMPDIR": str(root)}, 12.0, work)
                after = time.monotonic()
            self.assertEqual(code, 0)
            answer = json.loads(data.decode("utf-8"))
            argv = answer["argv"]
            self.assertEqual(argv[0], "--cloud-render-deadline")
            self.assertEqual(argv[2], "--cloud-render-budget")
            self.assertAlmostEqual(float(argv[3]), 12.0, places=6)
            self.assertGreaterEqual(float(argv[1]), before + 12.0 - 0.01)
            self.assertLessEqual(float(argv[1]), after + 12.0 + 0.01)
            for key in answer["env"]:
                self.assertNotIn("DEADLINE", key.upper())
                self.assertNotIn("BUDGET", key.upper())
            self.assertEqual(answer["req"], {"protocolVersion": 2, "evenOutVoiceLoudness": True})
            self.assertEqual(list(work.iterdir()), [])

    def test_large_stdin_with_stalled_child_times_out_and_leaves_no_temp_files(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-child-stdin-") as temporary:
            root = Path(temporary)
            work = root / "work"
            pid_file = root / "grandchild.pid"
            script = root / "worker.py"
            # Never reads stdin: a pipe write >64 KiB would block before polling starts.
            script.write_text(
                "import subprocess, sys, time\n"
                "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(60)'])\n"
                f"open({str(pid_file)!r}, 'w').write(str(child.pid))\n"
                "time.sleep(60)\n", encoding="utf-8")
            big_request = {"protocolVersion": 2, "episodeNotes": "x" * 300_000}
            with patch.object(prepare_render, "WORKER_PATH", script):
                started = time.monotonic()
                with self.assertRaisesRegex(prepare_render.RenderRejected, "render_timeout"):
                    prepare_render._run_child(big_request, {"PATH": "/usr/bin:/bin"}, 0.8, work)
                self.assertLess(time.monotonic() - started, 8.0)
            if pid_file.is_file():
                grandchild = int(pid_file.read_text(encoding="utf-8"))
                deadline = time.monotonic() + 2.0
                while time.monotonic() < deadline and base._is_running(grandchild):
                    time.sleep(0.05)
                self.assertFalse(base._is_running(grandchild))
            self.assertEqual(list(work.iterdir()), [])

    def test_non_positive_child_timeout_raises_without_spawning(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-child-zero-") as temporary:
            work = Path(temporary) / "work"
            with patch.object(prepare_render.subprocess, "Popen") as popen:
                for value in (0.0, -1.0):
                    with self.assertRaisesRegex(prepare_render.RenderRejected, "render_timeout"):
                        prepare_render._run_child({}, {"PATH": "/usr/bin:/bin"}, value, work)
            popen.assert_not_called()
class FakeUploadTransport:
    def __init__(self, existing: bytes | None = None) -> None:
        self.objects: dict[str, bytes] = {}
        if existing is not None:
            self.objects["prep/r/ready.mp3"] = existing
        self.events: list[tuple[object, ...]] = []
    def stat(self, bucket: str, name: str) -> tuple[int, str]:
        self.events.append(("stat", name))
        if name not in self.objects:
            raise TransportError("http_404")
        return len(self.objects[name]), "1"
    def stream_create(self, bucket: str, name: str, source, length: int,
                      content_type: str) -> None:
        self.events.append(("stream_create", name, length, content_type))
        if name in self.objects:
            raise ObjectExists("object_exists")
        payload = source.read()
        if len(payload) != length:
            raise TransportError("gcs_read_short")
        self.objects[name] = payload
class UploadTests(unittest.TestCase):
    def test_uploads_ready_mp3_once_as_audio_mpeg_and_checks_size(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-upload-test-") as temporary:
            path = Path(temporary) / "ready.mp3"
            path.write_bytes(b"ID3audio bytes here")
            transport = FakeUploadTransport()
            name = prepare_render.publish_ready(transport, "bucket", "r", path, len(path.read_bytes()))
            self.assertEqual(name, "prep/r/ready.mp3")
            self.assertEqual(transport.objects[name], path.read_bytes())
            self.assertIn(("stream_create", name, len(path.read_bytes()), "audio/mpeg"),
                          transport.events)
            transport.events.clear()
            prepare_render.publish_ready(transport, "bucket", "r", path, len(path.read_bytes()))
            self.assertFalse(any(event[0] == "stream_create" for event in transport.events))
    def test_a_committed_upload_with_every_reply_lost_is_success(self) -> None:
        class Committed(FakeUploadTransport):
            def stream_create(self, *arguments) -> None:
                super().stream_create(*arguments)
                # What a connection reset while sending the retry looks like.
                raise TransportError("network_unavailable")

        class Nothing(FakeUploadTransport):
            def stream_create(self, *arguments) -> None:
                raise TransportError("network_unavailable")

        with tempfile.TemporaryDirectory(prefix="wilted-upload-test-") as temporary:
            path = Path(temporary) / "ready.mp3"
            path.write_bytes(b"ID3audio")
            self.assertEqual(prepare_render.publish_ready(Committed(), "bucket", "r", path, 8),
                             "prep/r/ready.mp3")
            with self.assertRaisesRegex(prepare_render.RenderRejected, "ready_upload_failed"):
                prepare_render.publish_ready(Nothing(), "bucket", "r", path, 8)

    def test_existing_object_with_another_size_is_a_mismatch(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-upload-test-") as temporary:
            path = Path(temporary) / "ready.mp3"
            path.write_bytes(b"new bytes")
            transport = FakeUploadTransport(existing=b"old")
            with self.assertRaisesRegex(prepare_render.RenderRejected, "ready_size_mismatch"):
                prepare_render.publish_ready(transport, "bucket", "r", path, len(b"new bytes"))
    def test_a_lost_upload_reply_is_settled_by_the_stored_size(self) -> None:
        from urllib.error import HTTPError, URLError

        class Opener:
            stored: int | None = None
            posts = 0

            def open(self, request, timeout=None):
                if "/computeMetadata/" in request.full_url:
                    return base.CloudOpenerReply(
                        200, b'{"access_token":"t","expires_in":3600}')
                if request.get_method() == "POST":
                    self.posts += 1
                    body = request.data.read()
                    if self.stored is None:
                        self.stored = len(body)
                        raise URLError("reply lost")
                    raise HTTPError(request.full_url, 412, "exists", {}, io.BytesIO(b"{}"))
                if self.stored is None:
                    raise HTTPError(request.full_url, 404, "missing", {}, io.BytesIO(b"{}"))
                return base.CloudOpenerReply(200, json.dumps(
                    {"size": str(self.stored), "generation": "1"}).encode())

        opener = Opener()
        transport = prepare_render.PrepareTransport(
            storage="http://127.0.0.1:1", metadata="http://127.0.0.1:1",
            opener=opener, sleep=lambda _seconds: None)
        with tempfile.TemporaryDirectory(prefix="wilted-upload-test-") as temporary:
            path = Path(temporary) / "ready.mp3"
            path.write_bytes(b"ID3 whole file")
            prepare_render.publish_ready(transport, "bucket", "r", path, 14)
        self.assertEqual((opener.posts, opener.stored), (2, 14))

    def test_http_transport_uses_create_only_streaming_post(self) -> None:
        from urllib.error import HTTPError

        class Reply:
            def __init__(self, status: int, body: bytes = b"{}") -> None:
                self.status, self.body = status, body
            def __enter__(self): return self
            def __exit__(self, *_a): pass
            def read(self): return self.body

        class Opener:
            def __init__(self) -> None:
                self.requests: list[object] = []
                self.uploaded: bytes | None = None
                self.stat_calls = 0
            def open(self, request, timeout=None):
                self.requests.append(request)
                if "/computeMetadata/" in request.full_url:
                    return Reply(200, b'{"access_token":"t","expires_in":3600}')
                if request.get_method() == "POST":
                    data = request.data
                    if not hasattr(data, "read"):
                        raise AssertionError("upload was not streamed")
                    self.uploaded = data.read(4) + data.read()
                    return Reply(200)
                self.stat_calls += 1
                if self.stat_calls == 1:
                    raise HTTPError(request.full_url, 404, "missing", {}, io.BytesIO(b"{}"))
                return Reply(200, json.dumps({"size": str(len(self.uploaded or b"")),
                                              "generation": "1"}).encode())

        opener = Opener()
        transport = prepare_render.PrepareTransport(
            storage="http://127.0.0.1:1", metadata="http://127.0.0.1:1",
            opener=opener, sleep=lambda _s: None)
        expected = b"ID3streamed bytes"
        with tempfile.TemporaryDirectory(prefix="wilted-upload-test-") as temporary:
            path = Path(temporary) / "ready.mp3"
            path.write_bytes(expected)
            prepare_render.publish_ready(transport, "bucket", "r", path, len(expected))
        post = next(r for r in opener.requests if r.get_method() == "POST")
        self.assertIn("ifGenerationMatch=0", post.full_url)
        self.assertIn("uploadType=media", post.full_url)
        self.assertIn("name=prep%2Fr%2Fready.mp3", post.full_url)
        self.assertEqual(post.get_header("Content-type"), "audio/mpeg")
        self.assertEqual(opener.uploaded, expected)
class PrepareJobRenderIntegrationTests(unittest.TestCase):
    def _run(self, *, renderer=None):
        body = b"ID3\x04\x00\x00\x00\x00\x00\x00audio"
        storage = base.FakeStorage({base.REQUEST: base._request(audio_seconds=2.0)})
        patches = [
            patch.object(prepare_job.ffmpeg, "iter_pcm_windows",
                         lambda path, media_type: iter([(0, base._pcm(2.0))])),
            *base.render_patches(),
        ]
        if renderer is not None:
            patches.append(patch.object(prepare_render, "render_worker", renderer))
        stdout = io.StringIO()
        with redirect_stdout(stdout):
            for context in patches:
                context.start()
            try:
                status = prepare_job.main(
                    ["prepare", base.REQUEST_ID], base._env(), transport=storage,
                    fetcher=base.FakeDownload(body),
                    engine_factory=lambda _path: base.FakeEngine())
            finally:
                for context in reversed(patches):
                    context.stop()
        return status, storage, stdout.getvalue()
    def test_stop_before_result_write_leaves_no_result_json(self) -> None:
        real_publish = prepare_render.publish_ready
        storages = []

        def stop_after_upload(transport, *args, **kwargs):
            storages.append(transport)
            real_publish(transport, *args, **kwargs)
            raise SystemExit(9)

        with patch.object(prepare_render, "publish_ready", stop_after_upload):
            with self.assertRaises(SystemExit):
                self._run()
        self.assertNotIn(base.RESULT, storages[0].objects)
        self.assertIn(f"prep/{base.REQUEST_ID}/ready.mp3", storages[0].objects)

    def test_render_failure_is_a_fixed_failure_document_without_message(self) -> None:
        def failing(**_kwargs):
            raise prepare_render.RenderRejected("cut-render-failed")
        status, storage, _out = self._run(renderer=failing)
        self.assertEqual(status, 2)
        document = json.loads(storage.objects[base.RESULT])
        self.assertEqual(document, {"schema": 1, "ok": False, "failure": "cut-render-failed"})
        self.assertNotIn(f"prep/{base.REQUEST_ID}/ready.mp3", storage.objects)
    def test_result_records_worker_and_output_fields(self) -> None:
        status, storage, _out = self._run()
        self.assertEqual(status, 0)
        document = json.loads(storage.objects[base.RESULT])
        self.assertIn("worker", document)
        self.assertNotIn("audioPath", document["worker"])
        self.assertEqual(document["output"], {
            "sha256": document["sourceSHA256"], "byteCount": document["byteCount"],
            "changed": False})
        self.assertIn(f"prep/{base.REQUEST_ID}/ready.mp3", storage.objects)


if __name__ == "__main__":
    unittest.main(verbosity=2)
