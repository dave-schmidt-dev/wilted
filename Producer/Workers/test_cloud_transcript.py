"""Tests for the cloud transcript source, driven by a fake ``gcloud`` executable.

No test contacts Google Cloud or runs local speech-to-text: the fake answers every
command, and the local speech module is replaced by one that fails the test if called.
"""
from __future__ import annotations

import contextlib
import io
import json
import os
import shutil
import tempfile
import unittest
import wave
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

from wilted_worker import cloud_transcript as ct
from wilted_worker import cue_timing as _worker_cue_timing
from wilted_worker import labeller_cues as _worker_labeller_cues
from wilted_worker import transcript_sources as _worker_transcript_sources
from wilted_worker.constants import (
    ALIGNED_STT_CLOUD_MODEL,
    ALIGNED_STT_MODELS,
    CLOUD_MODEL_HASHES,
    CLOUD_STORE_RETENTION_S,
)
from wilted_worker.reporting import WorkerError
from worker_test_fake_gcloud import BUCKET, IMAGE_DIGEST, FakeGcloud
from worker_test_support import REPO_ROOT, install_fake_wilted, synthetic_render, wp

AUDIO_SECONDS = 90.0


def fake_pcm(_audio, scratch):
    """Stand in for the ffmpeg decode: deterministic 16 kHz mono PCM of AUDIO_SECONDS."""
    import hashlib
    size = int(AUDIO_SECONDS * ct.BYTES_PER_SECOND)
    raw = scratch / "audio.raw"
    raw.write_bytes((bytes(range(250)) * (size // 250 + 1))[:size])
    return raw, hashlib.sha256(raw.read_bytes()).hexdigest(), size


class CloudTestCase(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="wilted-cloud-")
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        self.audio = self.directory / "source.mp3"
        self.audio.write_bytes(b"original audio")
        self.store = self.directory / "store"
        self.fake = FakeGcloud(self.directory)
        stt = install_fake_wilted(transcriptions={})
        self.local_stt = mock.Mock(side_effect=AssertionError("local speech-to-text must not run"))
        stt.transcribe_audio = self.local_stt
        for patcher in (
            mock.patch.object(ct, "_prepare_pcm", fake_pcm),
            mock.patch.object(_worker_cue_timing, "probe_duration", return_value=AUDIO_SECONDS),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)

    def config(self, **overrides):
        config = {"bucket": BUCKET, "job": "wilted-transcribe", "region": "us-central1",
                  "imageDigest": IMAGE_DIGEST, "storeDirectory": str(self.store),
                  "gcloud": str(self.fake.path), "pollSeconds": 0.01}
        config.update(overrides)
        return config

    def request(self, **overrides):
        request = {
            "protocolVersion": 2, "audioPath": str(self.audio), "workDir": str(self.directory),
            "sourceHash": "sha256:source-one", "alignedTranscriptModel": ALIGNED_STT_CLOUD_MODEL,
            "transcriptPolicy": "alwaysTranscribe", "adStage": "transcript",
            "cloudTranscript": self.config(),
        }
        request.update(overrides)
        return request

    def run_request(self, request, duration=AUDIO_SECONDS):
        with redirect_stderr(io.StringIO()) as stderr, synthetic_render(duration):
            try:
                return wp.run(request), stderr.getvalue()
            except WorkerError as error:
                error.stderr = stderr.getvalue()
                raise

    def cut_request(self, digest, **overrides):
        request = self.request(
            adStage="cut", removeAds=True, outputPath=str(self.directory / "prepared.mp3"),
            labelledBreaks=[{"start": 30.0, "end": 59.5, "kind": "sponsor", "label": "must-cut", "advertisers": []}],
            labellerCuesDigest=digest, **overrides)
        return request

    def stored_files(self):
        return sorted(self.store.glob("*.json")) if self.store.exists() else []


class RoundTripTests(CloudTestCase):
    def test_round_trip_returns_cues_the_cut_stage_accepts_with_a_matching_digest(self):
        result, stderr = self.run_request(self.request())
        self.assertEqual(self.fake.commands(), [
            "run jobs describe", "storage cp", "run jobs execute", "run jobs executions describe",
            "run jobs executions describe", "run jobs executions describe", "storage cp",
            "storage rm", "storage rm"])
        self.assertEqual(self.fake.objects(), [])
        saved = ct.TranscriptStore(self.store).load("sha256:source-one", IMAGE_DIGEST)
        digest = _worker_labeller_cues.serialize_labeller_cues(_worker_labeller_cues.build_labeller_cues(saved))[1]
        self.assertEqual(result["labellerCuesDigest"], digest)
        self.assertEqual(result["timing"], "aligned")
        before = self.fake.calls()
        cut, _ = self.run_request(self.cut_request(digest))
        self.assertEqual(cut["report"]["outcome"], "cut")
        self.assertEqual(cut["report"]["audit"]["adEngine"], "labelled")
        self.assertEqual(self.fake.calls(), before, "the cut stage reads the saved transcript, no gcloud call")
        self.local_stt.assert_not_called()

    def test_execution_report_and_progress_stages(self):
        result, stderr = self.run_request(self.request())
        report = result["cloud"]
        self.assertEqual(report["executionName"], "wilted-transcribe-x7k2p")
        self.assertEqual(report["seconds"], 120.5)
        self.assertEqual(report["estimatedUSD"], round(120.5 * 0.000044, 6))
        self.assertEqual(report["imageDigest"], IMAGE_DIGEST)
        stages = [json.loads(line)["stage"] for line in stderr.splitlines() if line.startswith("{")]
        for stage in ("cloud.upload", "cloud.run", "cloud.download", "cloud.execution", "cloud.transcript.saved"):
            self.assertIn(stage, stages)

    def test_execute_call_shape_and_scaled_timeout(self):
        self.run_request(self.request())
        execute = next(call for call in self.fake.calls() if call[:3] == ["run", "jobs", "execute"])
        self.assertEqual(execute[:3], ["run", "jobs", "execute"])
        self.assertIn("--async", execute)
        self.assertIn("--format=json", execute)
        self.assertIn("--task-timeout=600s", execute)
        self.assertEqual(execute[execute.index("--region") + 1], "us-central1")
        arguments = next(a for a in execute if a.startswith("--args=")).split("=", 1)[1].split(",")
        self.assertEqual(arguments[2:], [str(int(AUDIO_SECONDS * 32000)), f"{AUDIO_SECONDS:.6f}"])
        self.assertEqual([ct.task_timeout_seconds(s) for s in (90, 7200, 14400, 40000)], [600, 2700, 5100, 10800])


class RouteTests(CloudTestCase):
    def test_every_route_reads_the_saved_transcript_and_never_runs_local_speech(self):
        self.run_request(self.request())
        calls = len(self.fake.calls())
        routes = {
            "ad-removal-off": self.request(adStage=None, removeAds=False),
            "keep-whole": self.request(adStage=None, removeAds=False, transcriptPolicy="bestAvailable"),
            "ad-free transcript stage": self.request(),
        }
        for name, request in routes.items():
            with self.subTest(route=name):
                request = {key: value for key, value in request.items() if value is not None}
                result, _ = self.run_request(request)
                self.assertEqual(result["timing"], "aligned")
                self.assertNotIn("cloud", result)
        removal_off, _ = self.run_request({k: v for k, v in self.request(removeAds=False).items() if k != "adStage"})
        self.assertEqual([cue["text"] for cue in removal_off["cues"]], ["cloud cue 0", "cloud cue 1", "cloud cue 2"])
        self.assertEqual(len(self.fake.calls()), calls)
        self.local_stt.assert_not_called()

    def test_ad_removal_off_route_runs_the_job_when_nothing_is_saved(self):
        request = {k: v for k, v in self.request(removeAds=False).items() if k != "adStage"}
        result, _ = self.run_request(request)
        self.assertEqual(result["cloud"]["executionName"], "wilted-transcribe-x7k2p")
        self.assertEqual(len(self.stored_files()), 1)
        self.local_stt.assert_not_called()

    def test_cut_stage_without_a_saved_transcript_fails_missing(self):
        with self.assertRaises(WorkerError) as raised:
            self.run_request(self.cut_request("0" * 64))
        self.assertEqual(raised.exception.code, "cloud-transcript-missing")
        self.assertEqual(self.fake.calls(), [])
        self.local_stt.assert_not_called()

    def test_local_daemon_path_refuses_the_cloud_model_and_the_32_entry_cache_ignores_it(self):
        with self.assertRaises(WorkerError) as raised:
            _worker_transcript_sources.transcribe_with_daemon(self.audio, ALIGNED_STT_CLOUD_MODEL)
        self.assertEqual(raised.exception.code, "cloud-transcript-missing")
        request = self.request()
        self.assertIsNone(_worker_transcript_sources._aligned_cache_directory(request))
        self.assertIsNone(_worker_transcript_sources._load_cached_aligned_segments(
            request, "sha256:source-one", ALIGNED_STT_CLOUD_MODEL))
        self.local_stt.assert_not_called()

    def test_model_is_admitted_and_pinned_to_the_server_lock(self):
        self.assertIn(ALIGNED_STT_CLOUD_MODEL, ALIGNED_STT_MODELS)
        lock = REPO_ROOT / "Server" / "model.lock"
        if lock.exists():
            self.assertEqual(CLOUD_MODEL_HASHES, json.loads(lock.read_text())["files"])


class FailureTests(CloudTestCase):
    def assert_fails(self, code, request=None, duration=AUDIO_SECONDS):
        with self.assertRaises(WorkerError) as raised:
            self.run_request(request or self.request(), duration)
        self.assertEqual(raised.exception.code, code)
        self.assertEqual(self.fake.objects(), [], "no uploaded object may remain")
        self.assertEqual(self.stored_files(), [])
        self.local_stt.assert_not_called()
        return raised.exception

    def test_auth_failures_are_typed_before_or_after_upload(self):
        message = "ERROR: There was a problem refreshing your current auth tokens: Reauthentication failed."
        for key in ("jobs-describe", "upload", "execute"):
            with self.subTest(failing=key):
                self.fake.configure(fail={key: message})
                self.assert_fails("cloud-auth")
        self.assertEqual(self.fake.objects(), [])

    def test_missing_gcloud_is_an_auth_failure(self):
        request = self.request()
        request["cloudTranscript"]["gcloud"] = str(self.directory / "absent-gcloud")
        self.assert_fails("cloud-auth", request)

    def test_job_failure_and_cloud_timeout(self):
        self.fake.configure(phases=["running", "failed"])
        self.assert_fails("cloud-job-failed")
        self.fake.configure(phases=["running", "timeout"])
        self.assert_fails("cloud-timeout")

    def test_cancelled_execution_is_a_job_failure(self):
        self.fake.configure(phases=["cancelled"])
        self.assert_fails("cloud-job-failed")

    def test_hung_execution_times_out_and_is_cancelled(self):
        self.fake.configure(phases=["running"])
        request = self.request()
        request["cloudTranscript"]["maxWaitSeconds"] = 0.1
        self.assert_fails("cloud-timeout", request)
        self.assertIn("run jobs executions cancel", self.fake.commands())

    def test_quit_cancels_the_wait_and_cleans_up(self):
        self.fake.configure(phases=["running"])
        with mock.patch.object(ct, "_sleep", side_effect=SystemExit(143)):
            with self.assertRaises(SystemExit):
                self.run_request(self.request())
        self.assertIn("run jobs executions cancel", self.fake.commands())
        self.assertEqual(self.fake.objects(), [])

    def test_changed_image_digest_stops_before_any_upload(self):
        other = IMAGE_DIGEST.replace("a", "b")
        self.fake.configure(deployedImage=f"us-docker.pkg.dev/wilted-test/wilted/transcribe@{other}")
        self.assert_fails("cloud-image-changed")
        self.assertEqual(self.fake.commands(), ["run jobs describe"])

    def test_unreadable_deployed_image_cannot_be_proven(self):
        self.fake.configure(deployedImage="us-docker.pkg.dev/wilted-test/wilted/transcribe:latest@")
        self.assert_fails("cloud-image-changed")
        self.assertEqual(self.fake.commands(), ["run jobs describe"])

    def test_audio_over_four_hours_is_too_long_before_any_call(self):
        self.assert_fails("cloud-too-long", duration=4 * 3600 + 1.0)
        self.assertEqual(self.fake.calls(), [])

    def test_invalid_results_are_typed_and_leave_nothing(self):
        other = "sha256:" + "c" * 64
        cases = {
            "wrong audio hash": ({"sha256": "0" * 64}, "cloud-result-invalid"),
            "other model files": ({"modelHashes": {"tokens.txt": "0" * 64}}, "cloud-result-invalid"),
            "no image digest": ({"imageDigest": None}, "cloud-image-changed"),
            "other image": ({"imageDigest": other}, "cloud-image-changed"),
            "no cues": ({"cues": None}, "cloud-result-invalid"),
            "other schema": ({"schema": 2}, "cloud-result-invalid"),
            "other duration": ({"durationSeconds": 12.0}, "cloud-result-invalid"),
            "cue over Swift limit": ({"cues": [{"id": 0, "start": 0.0, "end": 5.0, "text": "x" * 8193}]},
                                     "cloud-result-invalid"),
            "cue after the audio": ({"cues": [{"id": 0, "start": 95.0, "end": 96.0, "text": "late"}]},
                                    "cloud-result-invalid"),
            "cue ids skip": ({"cues": [{"id": 1, "start": 0.0, "end": 5.0, "text": "a"}]}, "cloud-result-invalid"),
            "unordered cues": ({"cues": [{"id": 0, "start": 9.0, "end": 10.0, "text": "a"},
                                         {"id": 1, "start": 1.0, "end": 2.0, "text": "b"}]}, "cloud-result-invalid"),
        }
        for name, (document, code) in cases.items():
            with self.subTest(case=name):
                self.fake.configure(document=document)
                self.assert_fails(code)

    def test_malformed_execution_descriptions_fail_typed(self):
        name = "wilted-transcribe-x7k2p"
        for text in ("not json", "[]", json.dumps({"metadata": {"name": name}}),
                     json.dumps({"metadata": {"name": "other"}, "status": {"conditions": []}}),
                     json.dumps({"metadata": {"name": name}, "status": {"conditions": [
                         {"type": "Completed", "status": "True"}], "startTime": "2026-12-18T20:30:00Z"}})):
            with self.subTest(text=text[:40]), self.assertRaises(WorkerError) as raised:
                ct._execution_state(text, name)
            self.assertEqual(raised.exception.code, "cloud-result-invalid")

    def test_invalid_cloud_config_is_an_invalid_request(self):
        for key in ("bucket", "job", "region", "imageDigest", "storeDirectory"):
            with self.subTest(missing=key):
                request = self.request()
                del request["cloudTranscript"][key]
                self.assert_fails("invalid-request", request)
        self.assertEqual(self.fake.calls(), [])


class StoreTests(CloudTestCase):
    def segments(self):
        from wilted_worker.cue_timing import CachedAlignedSegment
        return [CachedAlignedSegment("hello there", 0.0, 2.0), CachedAlignedSegment("goodbye", 2.5, 4.0)]

    def test_saved_transcript_is_private_and_keyed_by_source_model_and_digest(self):
        store = ct.TranscriptStore(self.store)
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {"executionName": "e"})
        (path,) = self.stored_files()
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.store.stat().st_mode & 0o777, 0o700)
        self.assertEqual([s.text for s in store.load("sha256:one", IMAGE_DIGEST)], ["hello there", "goodbye"])
        self.assertIsNone(store.load("sha256:two", IMAGE_DIGEST))
        self.assertIsNone(store.load("sha256:one", "sha256:" + "d" * 64))

    def test_expired_and_corrupt_entries_are_dropped(self):
        store = ct.TranscriptStore(self.store)
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        (path,) = self.stored_files()
        with mock.patch.object(ct, "_clock", return_value=path.stat().st_mtime + CLOUD_STORE_RETENTION_S + 5):
            self.assertIsNone(store.load("sha256:one", IMAGE_DIGEST))
        self.assertEqual(self.stored_files(), [])
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        (path,) = self.stored_files()
        path.write_text("{broken")
        self.assertIsNone(store.load("sha256:one", IMAGE_DIGEST))
        self.assertEqual(self.stored_files(), [])

    def test_store_is_size_bounded_and_prunes_old_entries(self):
        store = ct.TranscriptStore(self.store)
        with mock.patch.object(ct, "_clock", return_value=1_000_100.0):
            for index in range(3):
                store.save(f"sha256:{index}", IMAGE_DIGEST, self.segments(), {})
                newest = max(self.stored_files(), key=lambda p: p.stat().st_mtime)
                os.utime(newest, (1_000_000 + index, 1_000_000 + index))
            (self.store / ".cloud-stray.tmp").write_text("x")
            size = max(path.stat().st_size for path in self.stored_files())
            with mock.patch.object(ct, "CLOUD_STORE_MAX_BYTES", size * 2):
                store.prune()
        self.assertEqual(len(self.stored_files()), 2)
        self.assertIsNone(ct.TranscriptStore(self.store).load("sha256:0", IMAGE_DIGEST))
        self.assertEqual(sorted(p.name for p in self.store.iterdir() if p.suffix != ".json"), [])

    def test_second_preparation_reuses_the_store_without_a_new_job(self):
        self.run_request(self.request())
        calls = len(self.fake.calls())
        self.fake.configure(fail={"jobs-describe": "Reauthentication failed", "execute": "never"})
        result, stderr = self.run_request(self.request())
        self.assertEqual(result["timing"], "aligned")
        self.assertEqual(len(self.fake.calls()), calls)
        self.assertIn("cloud.transcript.reused", stderr)


@unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg is not installed")
class DecodeTests(unittest.TestCase):
    def test_audio_is_decoded_to_16_khz_mono_pcm(self):
        with tempfile.TemporaryDirectory(prefix="wilted-cloud-decode-") as scratch:
            source = Path(scratch) / "tone.wav"
            with contextlib.closing(wave.open(str(source), "wb")) as handle:
                handle.setnchannels(2)
                handle.setsampwidth(2)
                handle.setframerate(44100)
                handle.writeframes(b"\x00\x10" * 2 * 44100 * 2)
            raw, digest, size = ct._prepare_pcm(source, Path(scratch))
            self.assertEqual(size, 2 * 16000 * 2)
            self.assertEqual(len(digest), 64)
            self.assertTrue(raw.is_file())


if __name__ == "__main__":
    unittest.main()
