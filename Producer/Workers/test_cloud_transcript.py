"""Tests for the cloud transcript source, driven by a fake ``gcloud`` executable.

No test contacts Google Cloud or runs local speech-to-text: the fake answers every
command, and the local speech module is replaced by one that fails the test if called.
"""
from __future__ import annotations

import ast
import contextlib
import io
import json
import os
import shutil
import sys
import tempfile
import time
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
from worker_test_fake_gcloud import BUCKET, IMAGE_DIGEST, FakeGcloud, MODEL_HASHES
from worker_test_support import REPO_ROOT, install_fake_wilted, synthetic_render, wp

AUDIO_SECONDS = 90.0


def pinned_runtime_hashes(path: Path) -> dict:
    """MODEL_SHA256 read from ``Server/runtime.py`` by AST, so no test imports the server."""
    for node in reversed(ast.parse(path.read_text(encoding="utf-8")).body):
        if not isinstance(node, (ast.Assign, ast.AnnAssign)) or node.value is None:
            continue
        targets = node.targets if isinstance(node, ast.Assign) else [node.target]
        if any(isinstance(target, ast.Name) and target.id == "MODEL_SHA256" for target in targets):
            return ast.literal_eval(node.value)
    raise AssertionError("Server/runtime.py no longer pins MODEL_SHA256")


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
        for stage in ("cloud.upload", "cloud.run", "cloud.download", "cloud.execution", "cloud.saved"):
            self.assertIn(stage, stages)

    def test_submitted_names_the_execution_before_any_describe_call(self):
        seen = {}
        real_wait = ct._wait

        def wait(gcloud, name, timeout_s):
            seen["commands"] = self.fake.commands()
            seen["stderr"] = sys.stderr.getvalue()
            return real_wait(gcloud, name, timeout_s)

        with mock.patch.object(ct, "_wait", wait):
            result, stderr = self.run_request(self.request())
        self.assertEqual(seen["commands"][-1], "run jobs execute", "nothing was described before the name was reported")
        self.assertNotIn("run jobs executions describe", seen["commands"])
        records = [json.loads(line) for line in seen["stderr"].splitlines() if line.startswith("{")]
        submitted = [r for r in records if r["stage"] == "cloud.submitted"]
        self.assertEqual(len(submitted), 1)
        self.assertEqual(submitted[0]["executionName"], "wilted-transcribe-x7k2p")
        self.assertEqual(submitted[0]["requestID"], result["cloud"]["requestID"])
        stages = [r["stage"] for r in records]
        self.assertLess(stages.index("cloud.run"), stages.index("cloud.submitted"), "cloud.run still reserves first")

    def test_progress_fields_are_optional_and_other_records_carry_neither(self):
        with redirect_stderr(io.StringIO()) as buffer:
            wp.progress("cloud.upload", "x")
            wp.progress("cloud.submitted", "y", execution_name="job-abc", request_id="id-1")
        plain, named = [json.loads(line) for line in buffer.getvalue().splitlines()]
        self.assertNotIn("executionName", plain)
        self.assertNotIn("requestID", plain)
        self.assertEqual((named["executionName"], named["requestID"]), ("job-abc", "id-1"))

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

    def test_model_is_admitted_and_pinned_to_the_server_lock_and_runtime(self):
        self.assertIn(ALIGNED_STT_CLOUD_MODEL, ALIGNED_STT_MODELS)
        lock = REPO_ROOT / "Server" / "model.lock"
        runtime = REPO_ROOT / "Server" / "runtime.py"
        self.assertTrue(lock.is_file(), "Server/model.lock must ship with the repo fixtures")
        self.assertTrue(runtime.is_file(), "Server/runtime.py must ship with the repo fixtures")
        self.assertEqual(CLOUD_MODEL_HASHES, json.loads(lock.read_text())["files"])
        self.assertEqual(CLOUD_MODEL_HASHES, pinned_runtime_hashes(runtime))
        self.assertEqual(MODEL_HASHES, CLOUD_MODEL_HASHES, "the fake must share the pinned hashes")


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
        self.fake.configure(phases=["running", "failed"], prewriteResult=True)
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

    def test_a_finished_execution_without_zero_counts_is_read_like_cloud_run_sends_it(self):
        # Regression 2026-12-20: Cloud Run left out failedCount/cancelledCount (zero) on a
        # successful run and the paid transcript was rejected as "missing timing or counts".
        name = "wilted-transcribe-x7k2p"
        def described(**counts):
            return json.dumps({"metadata": {"name": name}, "status": {
                "conditions": [{"type": "Completed", "status": "True"}],
                "startTime": "2026-12-20T20:36:21.654641Z", "completionTime": "2026-12-20T20:39:06.745265Z",
                **counts}})
        self.assertEqual(ct._execution_state(described(succeededCount=1), name)["state"], "succeeded")
        self.assertEqual(ct._execution_state(described(failedCount=1), name)["state"], "failed")
        self.assertEqual(ct._execution_state(described(), name)["state"], "failed")
        with self.assertRaises(WorkerError) as raised:
            ct._execution_state(described(succeededCount="1"), name)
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
            stale = self.store / ".cloud-crashed.tmp"
            stale.write_text("x")
            os.utime(stale, (1_000_100 - ct.CLOUD_STORE_TEMP_STALE_S - 5,) * 2)
            fresh = self.store / ".cloud-inflight.tmp"
            fresh.write_text("x")
            size = max(path.stat().st_size for path in self.stored_files())
            with mock.patch.object(ct, "CLOUD_STORE_MAX_BYTES", size * 2):
                store.prune()
        self.assertEqual(len(self.stored_files()), 2)
        self.assertIsNone(ct.TranscriptStore(self.store).load("sha256:0", IMAGE_DIGEST))
        self.assertFalse(stale.exists(), "a temporary from a dead save is reclaimed")
        self.assertEqual(sorted(p.name for p in self.store.iterdir() if p.suffix != ".json"),
                         [fresh.name], "a concurrent save's fresh temporary is kept")

    def test_prune_touches_only_this_stores_own_names(self):
        store = ct.TranscriptStore(self.store)
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        (record,) = self.stored_files()
        target = self.directory / "someone-elses.json"
        target.write_text("unrelated")
        for name, body in {"notes.txt": "unrelated", "almost-a-record.json": "unrelated",
                           "A" * 64 + ".json": "unrelated"}.items():
            (self.store / name).write_text(body)
        expired = self.store / ("b" * 64 + ".json")
        expired.write_text("old record")
        os.utime(expired, (time.time() - CLOUD_STORE_RETENTION_S - 60,) * 2)
        subdirectory = self.store / ("c" * 64 + ".json")
        subdirectory.mkdir()
        linked = self.store / ("d" * 64 + ".json")
        linked.symlink_to(target)
        fresh = self.store / ".cloud-inflight.tmp"
        fresh.write_text("in flight")
        stale = self.store / ".cloud-crashed.tmp"
        stale.write_text("crashed")
        os.utime(stale, (time.time() - ct.CLOUD_STORE_TEMP_STALE_S - 60,) * 2)
        store.prune()
        survivors = (record, self.store / "notes.txt", self.store / "almost-a-record.json",
                     self.store / ("A" * 64 + ".json"), subdirectory, linked, target, fresh)
        for survivor in survivors:
            with self.subTest(name=survivor.name):
                self.assertTrue(survivor.exists(), "prune must never touch an unowned name")
        self.assertTrue(linked.is_symlink(), "the link itself is never removed")
        self.assertEqual(target.read_text(), "unrelated", "the link target is never touched")
        self.assertFalse(expired.exists(), "an expired owned record is pruned")
        self.assertFalse(stale.exists(), "a stale owned temporary is pruned")

    def test_a_symlinked_store_directory_fails_closed_for_reads_and_prunes(self):
        store = ct.TranscriptStore(self.store)
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        linked_store = self.directory / "linked-store"
        linked_store.symlink_to(self.store, target_is_directory=True)
        with self.assertRaises(WorkerError) as raised:
            ct.TranscriptStore(linked_store).load("sha256:one", IMAGE_DIGEST)
        self.assertEqual(raised.exception.code, "cloud-store-unavailable")
        with mock.patch.object(ct, "CLOUD_STORE_MAX_BYTES", 1):
            ct.TranscriptStore(linked_store).prune()
        self.assertEqual(len(self.stored_files()), 1, "prune through a linked store touches nothing")

    def test_a_symlinked_record_fails_closed_without_following_the_link(self):
        target = self.directory / "someone-elses.json"
        target.write_text("unrelated transcript")
        store = ct.TranscriptStore(self.store)
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        (record,) = self.stored_files()
        record.unlink()
        record.symlink_to(target)
        with self.assertRaises(WorkerError) as raised:
            store.load("sha256:one", IMAGE_DIGEST)
        self.assertEqual(raised.exception.code, "cloud-store-unavailable")
        self.assertTrue(record.is_symlink(), "the link itself is neither followed nor removed")
        self.assertEqual(target.read_text(), "unrelated transcript")
        with mock.patch.object(ct, "CLOUD_STORE_MAX_BYTES", 1):
            store.prune()
        self.assertTrue(record.is_symlink(), "an over-budget prune still skips the link")

    def test_over_budget_eviction_deletes_only_owned_records(self):
        store = ct.TranscriptStore(self.store)
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        (record,) = self.stored_files()
        unowned = self.store / "large-unowned.json"
        unowned.write_text("x" * 1000)
        with mock.patch.object(ct, "CLOUD_STORE_MAX_BYTES", 1):
            store.prune()
        self.assertFalse(record.exists())
        self.assertTrue(unowned.exists())

    def test_prune_stays_in_the_opened_directory_during_a_swap(self):
        store = ct.TranscriptStore(self.store)
        store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        (record,) = self.stored_files()
        other = self.directory / "unrelated"
        other.mkdir()
        sentinel = other / record.name
        sentinel.write_text("preserve me")
        original = self.directory / "renamed"
        listdir = os.listdir

        def swap_during_listing(directory):
            names = listdir(directory)
            self.store.rename(original)
            self.store.symlink_to(other, target_is_directory=True)
            return names

        with mock.patch.object(os, "listdir", side_effect=swap_during_listing), \
                mock.patch.object(ct, "CLOUD_STORE_MAX_BYTES", 1):
            store.prune()
        self.assertEqual(sentinel.read_text(), "preserve me")
        self.assertFalse((original / record.name).exists())

    def test_prune_recognizes_a_real_save_temporary(self):
        store = ct.TranscriptStore(self.store)
        with mock.patch.object(os, "replace", wraps=os.replace) as replace:
            store.save("sha256:one", IMAGE_DIGEST, self.segments(), {})
        temporary = self.store / replace.call_args.args[0]
        temporary.write_text("in flight")
        store.prune()
        self.assertTrue(temporary.exists())
        os.utime(temporary, (time.time() - ct.CLOUD_STORE_TEMP_STALE_S - 1,) * 2)
        store.prune()
        self.assertFalse(temporary.exists())

    def test_a_deletion_failure_is_survived_and_the_budget_stays_honest(self):
        store = ct.TranscriptStore(self.store)
        with mock.patch.object(ct, "_clock", return_value=1_000_100.0):
            for index in range(3):
                store.save(f"sha256:{index}", IMAGE_DIGEST, self.segments(), {})
                newest = max(self.stored_files(), key=lambda p: p.stat().st_mtime)
                os.utime(newest, (1_000_000 + index, 1_000_000 + index))
        ordered = sorted(self.stored_files(), key=lambda p: p.stat().st_mtime)
        real_unlink = os.unlink

        def fail_oldest(path, *, dir_fd):
            if path == ordered[0].name:
                raise PermissionError("simulated busy file")
            real_unlink(path, dir_fd=dir_fd)

        with mock.patch.object(ct, "_clock", return_value=1_000_100.0), \
                mock.patch.object(ct, "CLOUD_STORE_MAX_BYTES", ordered[0].stat().st_size * 2), \
                mock.patch.object(os, "unlink", side_effect=fail_oldest) as removed:
            store.prune()
        self.assertEqual([call.args[0] for call in removed.call_args_list], [p.name for p in ordered[:2]])
        self.assertTrue(ordered[0].exists(), "a record whose deletion failed is kept")
        self.assertFalse(ordered[1].exists())
        self.assertTrue(ordered[2].exists())

    def test_a_transient_read_error_never_unlinks_a_valid_record_or_admits_a_paid_retry(self):
        self.run_request(self.request())
        (record,) = self.stored_files()
        calls = len(self.fake.calls())
        with mock.patch.object(ct.TranscriptStore, "_read_record", side_effect=PermissionError(13, "Denied")):
            with self.assertRaises(WorkerError) as raised:
                self.run_request(self.request())
        self.assertEqual(raised.exception.code, "cloud-store-unavailable")
        self.assertEqual(self.stored_files(), [record], "a transient read must not unlink a valid record")
        self.assertEqual(len(self.fake.calls()), calls, "a transient read must not admit a paid retry")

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
