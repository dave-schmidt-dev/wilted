"""Tests for the cloud prepare worker operations, driven by the fake gcloud."""
from __future__ import annotations

import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from wilted_worker import cloud_prepare as cp
from wilted_worker.cloud_prepare import cloud_prepare_task_timeout_seconds
from wilted_worker.cloud_transcript import TranscriptStore
from wilted_worker.constants import (
    CLOUD_PREPARE_MAX_OUTPUT_TOKENS, CLOUD_PREPARE_MAX_SOURCE_BYTES,
    CLOUD_PREPARE_MODEL_USD_PER_MILLION_INPUT, CLOUD_PREPARE_MODEL_USD_PER_MILLION_OUTPUT,
    CLOUD_PREPARE_TOKENS_PER_AUDIO_SECOND, CLOUD_TRANSFER_USD_PER_GIB)
from worker_test_fake_gcloud import (
    BUCKET, IMAGE_DIGEST, READY, SOURCE_SHA, FakeBucketTransport, FakeGcloud,
    execution_item, result_document,
)
from worker_test_support import REPO_ROOT, WORKER_PATH

if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

REQUEST_ID = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
ADDRESS = "https://media.example.test/episode.mp3?token=ADDRMARKER7f3a"
EXECUTION = "wilted-prepare-first"


class CloudPrepareTestCase(unittest.TestCase):
    def setUp(self) -> None:
        scratch = tempfile.TemporaryDirectory(prefix="wilted-prepare-test-")
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        self.fake = FakeGcloud(self.directory, executionName=EXECUTION)
        self.store = self.directory / "store"
        self.result_path = self.directory / "result.json"
        self.output_path = self.directory / "collected.mp3"

    def config(self, **overrides) -> dict:
        config = {"bucket": BUCKET, "job": "wilted-prepare", "region": "us-central1",
                  "imageDigest": IMAGE_DIGEST, "storeDirectory": str(self.store),
                  "gcloud": str(self.fake.path)}
        config.update(overrides)
        return config

    def prepare_request(self, **overrides) -> dict:
        request = {"schema": 1, "enclosureAddress": ADDRESS, "audioSeconds": 90.0,
                   "tokenBudget": 8192, "options": {}}
        request.update(overrides)
        return request

    def start_request(self, request_id: str = REQUEST_ID, **overrides) -> dict:
        request = {"operation": "cloud-start", "protocolVersion": 2,
                   "cloudTranscript": self.config(), "requestID": request_id,
                   "resultPath": str(self.result_path),
                   "prepareRequest": self.prepare_request()}
        request.update(overrides)
        return request

    def check_request(self, request_ids) -> dict:
        return {"operation": "cloud-check", "protocolVersion": 2,
                "cloudTranscript": self.config(), "requestIDs": list(request_ids)}

    def collect_request(self, request_id: str = REQUEST_ID, **overrides) -> dict:
        request = {"operation": "cloud-collect", "protocolVersion": 2,
                   "cloudTranscript": self.config(), "requestID": request_id,
                   "outputPath": str(self.output_path), "imageDigest": IMAGE_DIGEST}
        request.update(overrides)
        return request

    def discard_request(self, request_id: str = REQUEST_ID, **overrides) -> dict:
        request = {"operation": "cloud-discard", "protocolVersion": 2,
                   "cloudTranscript": self.config(), "requestID": request_id}
        request.update(overrides)
        return request

    def env(self) -> dict:
        return {**os.environ, "PYTHONPATH": os.pathsep.join(filter(None, [str(WORKER_PATH.parent), os.environ.get("PYTHONPATH")]))}

    def run_worker(self, request: dict, timeout: float = 20.0) -> tuple[subprocess.CompletedProcess, dict | None]:
        process = subprocess.run(
            [sys.executable, str(WORKER_PATH)], input=json.dumps(request),
            capture_output=True, text=True, timeout=timeout, env=self.env(),
            cwd=str(WORKER_PATH.parent))
        answer = json.loads(process.stdout) if process.stdout.strip() else None
        return process, answer

    def start_worker(self, request: dict) -> subprocess.Popen:
        process = subprocess.Popen(
            [sys.executable, str(WORKER_PATH)], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            env=self.env(), cwd=str(WORKER_PATH.parent))
        process.stdin.write(json.dumps(request))
        process.stdin.close()

        def cleanup() -> None:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=5)
            for stream in (process.stdin, process.stdout, process.stderr):
                if stream is not None and not stream.closed:
                    stream.close()

        self.addCleanup(cleanup)
        return process

    def put_job(self, request_id: str = REQUEST_ID, *, claim: str | None = EXECUTION,
                result: dict | None = None, ready: bytes = READY, stage: str | None = None) -> None:
        if claim is not None:
            self.fake.put(f"prep/{request_id}/claim", claim)
        if stage is not None:
            self.fake.put(f"prep/{request_id}/status.json", json.dumps({"stage": stage}))
        self.fake.put(f"prep/{request_id}/ready.mp3", ready)
        if result is not False:
            document = result if result is not None else result_document(request_id)
            self.fake.put(f"prep/{request_id}/result.json", json.dumps(document))

    def wait_for_call(self, prefix: list[str], timeout: float = 6.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if any(call[:len(prefix)] == prefix for call in self.fake.calls()):
                return True
            time.sleep(0.02)
        return False


class StartAndCollectTests(CloudPrepareTestCase):
    def test_start_returns_before_job_finishes_and_a_new_process_collects_matching_hash(self):
        process, answer = self.run_worker(self.start_request())
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual((answer["ok"], answer["state"], answer["executionName"]), (True, "started", EXECUTION))
        self.assertEqual((answer["repeated"], answer["imageDigest"]), (False, IMAGE_DIGEST))
        self.assertEqual(answer["taskTimeoutSeconds"], cloud_prepare_task_timeout_seconds(90.0))
        self.assertEqual(stat.S_IMODE(self.result_path.stat().st_mode), 0o600)
        self.assertEqual(json.loads(self.result_path.read_text()), answer)
        self.assertIn(f"req/{REQUEST_ID}.json", self.fake.objects())
        self.assertNotIn(f"prep/{REQUEST_ID}/result.json", self.fake.objects())
        execute = next(call for call in self.fake.calls() if call[:3] == ["run", "jobs", "execute"])
        self.assertIn("--async", execute)
        self.assertIn(f"--args=prepare,{REQUEST_ID}", execute)
        self.assertIn(f"--update-env-vars=WILTED_REQUEST_ID={REQUEST_ID}", execute)
        self.assertIn(f"--task-timeout={answer['taskTimeoutSeconds']}s", execute)
        self.put_job(claim=EXECUTION, stage="finishing")
        process, collected = self.run_worker(self.collect_request())
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual((collected["ok"], collected["audioPath"]), (True, str(self.output_path)))
        self.assertEqual(collected["result"]["worker"]["audioPath"], str(self.output_path))
        self.assertEqual(collected["bytesTransferred"], len(READY))
        self.assertEqual(self.output_path.read_bytes(), READY)
        self.assertEqual(hashlib.sha256(self.output_path.read_bytes()).hexdigest(),
                         hashlib.sha256(READY).hexdigest())
        self.assertEqual(stat.S_IMODE(self.output_path.stat().st_mode), 0o600)
        saved = TranscriptStore(self.store).load(SOURCE_SHA, IMAGE_DIGEST)
        self.assertEqual([cue.text for cue in saved], ["hello", "world"])
        self.assertIn(f"prep/{REQUEST_ID}/ready.mp3", self.fake.objects(), "collect never deletes the bucket copy")
        self.assertFalse(any(p.name.startswith(".cloud-collect-") for p in self.directory.iterdir()))

    def test_repeated_start_after_lost_reply_uploads_and_submits_nothing_new(self):
        self.fake.configure(executeReply="lost")
        _, first = self.run_worker(self.start_request())
        self.assertEqual((first["ok"], first["state"], first["executionName"]), (True, "start-unknown", None))
        uploads = self.fake.commands().count("storage cp")
        executes = self.fake.commands().count("run jobs execute")
        objects = self.fake.objects()
        self.assertEqual((uploads, executes), (1, 1))
        _, repeated = self.run_worker(self.start_request(uncertain=True))
        self.assertEqual((repeated["ok"], repeated["state"], repeated["executionName"]),
                         (True, "started", EXECUTION))
        self.assertIs(repeated["repeated"], True)
        self.assertEqual(self.fake.commands().count("storage cp"), uploads, "no second upload")
        self.assertEqual(self.fake.commands().count("run jobs execute"), executes, "no second submit")
        self.assertEqual(self.fake.objects(), objects)

    def test_lost_upload_reply_reads_the_request_back_and_starts_once(self):
        self.fake.configure(lostCreate=["request"])
        _, answer = self.run_worker(self.start_request())
        self.assertEqual((answer["ok"], answer["state"], answer["executionName"]),
                         (True, "started", EXECUTION))
        self.assertEqual(self.fake.commands().count("storage cp"), 1)
        self.assertEqual(self.fake.commands().count("run jobs execute"), 1)
        self.assertEqual(self.fake.get(f"req/{REQUEST_ID}.json").decode(), next(
            text for call, text in zip(self.fake.calls(), self.fake.inputs())
            if call[:2] == ["storage", "cp"] and "-" in call))

    def test_unreadable_list_or_claim_returns_start_unknown_without_upload(self):
        self.fake.configure(rawList="not json")
        _, answer = self.run_worker(self.start_request(uncertain=True))
        self.assertEqual((answer["ok"], answer["state"], answer["executionName"]),
                         (True, "start-unknown", None))
        self.assertEqual(self.fake.commands(), ["run jobs executions list"])
        self.fake.configure(rawList="[]", fail={"cat": "ERROR: PERMISSION_DENIED"})
        _, again = self.run_worker(self.start_request(uncertain=True))
        self.assertEqual((again["ok"], again["state"]), (True, "start-unknown"))
        self.assertEqual(self.fake.commands().count("storage cp"), 0)
        self.assertEqual(self.fake.commands().count("run jobs execute"), 0)
        self.assertEqual(self.fake.objects(), [])

    def test_any_fault_during_execute_answers_start_unknown_and_never_not_submitted(self):
        real_run = cp._Gcloud.run

        def run(gcloud, args, **options):
            if args[:3] == ["run", "jobs", "execute"]:
                raise UnicodeDecodeError("utf-8", b"\xff", 0, 1, "invalid start byte")
            return real_run(gcloud, args, **options)

        with mock.patch.object(cp._Gcloud, "run", run):
            answer = cp.cloud_prepare(self.start_request())
        self.assertEqual((answer["ok"], answer["state"]), (True, "start-unknown"))
        self.assertNotIn("submitted", answer)
        self.assertEqual(json.loads(self.result_path.read_text()), answer)

    def test_closed_progress_pipe_or_unexpected_fault_never_denies_a_possible_run(self):
        real_progress = cp._worker_reporting.progress

        def closed(stage, *args, **fields):
            if stage.startswith("cloud.submit"):
                raise BrokenPipeError
            real_progress(stage, *args, **fields)

        with mock.patch.object(cp._worker_reporting, "progress", closed):
            started = cp.cloud_prepare(self.start_request())
        self.assertEqual((started["ok"], started["state"], started["executionName"]),
                         (True, "started", EXECUTION))
        with mock.patch.object(cp, "list_execution_items", side_effect=RuntimeError("unexpected")):
            unsure = cp.cloud_prepare(self.start_request(uncertain=True))
        self.assertEqual((unsure["ok"], unsure["state"]), (True, "start-unknown"))
        self.assertNotIn("submitted", unsure)
        self.assertEqual(self.fake.commands().count("run jobs execute"), 1)

    def test_a_claim_hidden_by_a_sign_in_error_is_not_read_as_absent(self):
        self.fake.configure(rawList="[]", fail={"cat-claim": "ERROR: gcloud auth: credential file not found"})
        _, answer = self.run_worker(self.start_request(uncertain=True))
        self.assertEqual((answer["ok"], answer["state"]), (True, "start-unknown"))
        self.assertEqual(self.fake.commands().count("run jobs execute"), 0)

    def test_audio_over_four_hours_and_bad_request_shapes_are_fixed_failures(self):
        too_long = self.prepare_request(audioSeconds=4 * 3600 + 1.0)
        process, answer = self.run_worker(self.start_request(prepareRequest=too_long))
        self.assertEqual(process.returncode, 1)
        self.assertEqual((answer["ok"], answer["code"], answer["submitted"]),
                         (False, "cloud-too-long", False))
        self.assertNotIn(ADDRESS, json.dumps(answer))
        self.assertEqual(self.fake.calls(), [])
        self.assertEqual(json.loads(self.result_path.read_text()), answer)
        for change in ({"uncertain": "yes"}, {"prepareRequest": {**self.prepare_request(), "extra": 1}},
                       {"prepareRequest": self.prepare_request(audioSeconds=0)},
                       {"prepareRequest": self.prepare_request(audioSeconds=-30_000.0)}):
            with self.subTest(change=change):
                _, failed = self.run_worker(self.start_request(**change))
                self.assertEqual((failed["ok"], failed["code"]), (False, "invalid-request"))
        # The claimed request ID and its status survive an outcome; image changes refuse before upload.
        other = "sha256:" + "b" * 64
        self.fake.configure(deployedImage=f"us-docker.pkg.dev/wilted-test/wilted/prepare@{other}")
        _, changed = self.run_worker(self.start_request())
        self.assertEqual((changed["ok"], changed["code"], changed["submitted"]),
                         (False, "cloud-image-changed", False))
        self.assertEqual(self.fake.commands(), ["run jobs describe"])


class CheckTests(CloudPrepareTestCase):
    def test_check_returns_each_state_from_one_execution_list(self):
        ids = {
            "not": "00000000-0000-4000-8000-000000000001",
            "running": "00000000-0000-4000-8000-000000000002",
            "finished": "00000000-0000-4000-8000-000000000003",
            "died": "00000000-0000-4000-8000-000000000004",
            "gone": "00000000-0000-4000-8000-000000000005",
        }
        self.fake.set_executions([
            execution_item("wilted-prepare-loser", ids["running"], "succeeded"),
            execution_item("wilted-prepare-run", ids["running"], "running"),
            execution_item("wilted-prepare-fin", ids["finished"], "succeeded"),
            execution_item("wilted-prepare-died", ids["died"], "failed"),
        ])
        self.fake.put(f"prep/{ids['running']}/claim", "wilted-prepare-run")
        self.fake.put(f"prep/{ids['running']}/status.json", json.dumps({"stage": "transcribing"}))
        self.fake.put(f"prep/{ids['finished']}/result.json", json.dumps(result_document(
            ids["finished"], output={"sha256": "c" * 64, "byteCount": 1234, "changed": True},
            unansweredRequests=2)))
        self.fake.put(f"prep/{ids['died']}/claim", "wilted-prepare-died")
        self.fake.put(f"prep/{ids['died']}/status.json", json.dumps({"stage": "transcribing"}))
        self.fake.put(f"prep/{ids['gone']}/claim", "discarded")
        process, answer = self.run_worker(self.check_request(ids.values()))
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertTrue(answer["ok"])
        runs = answer["runs"]
        self.assertEqual(set(runs), set(ids.values()))
        self.assertEqual(runs[ids["not"]]["state"], "not-started")
        self.assertEqual(runs[ids["not"]]["executions"], [])
        running = runs[ids["running"]]
        self.assertEqual((running["state"], running["stage"], running["claimedExecution"]),
                         ("running", "transcribing", "wilted-prepare-run"))
        self.assertEqual([row["name"] for row in running["executions"]],
                         ["wilted-prepare-loser", "wilted-prepare-run"])
        self.assertEqual(running["executions"][1]["state"], "running")
        self.assertEqual(running["executions"][1]["createdAt"], 1_000.0)
        self.assertIsNone(running["executions"][1]["completedAt"])
        finished = runs[ids["finished"]]
        self.assertEqual((finished["state"], finished["failure"], finished["outputByteCount"]),
                         ("finished", None, 1234))
        self.assertEqual((finished["unansweredRequests"], finished["audioSeconds"]), (2, 90.0))
        self.assertEqual(finished["usage"], [{"request": "ads"}])
        died = runs[ids["died"]]
        self.assertEqual((died["state"], died["failure"], died["stage"], died["claimedExecution"]),
                         ("failed", "run-died", None, "wilted-prepare-died"))
        self.assertEqual(died["executions"][0]["state"], "failed")
        gone = runs[ids["gone"]]
        self.assertEqual((gone["state"], gone["discarded"]), ("gone", True))
        self.assertEqual(self.fake.commands().count("run jobs executions list"), 1)
        status_cats = [call for call in self.fake.calls()
                       if call[:2] == ["storage", "cat"] and call[-1].endswith("status.json")]
        self.assertEqual(len(status_cats), 1, "only the running request reads status.json")

    def test_check_unknown_malformed_result_timeout_and_result_failure(self):
        ids = {
            "unknown": "10000000-0000-4000-8000-000000000001",
            "malformed": "10000000-0000-4000-8000-000000000002",
            "timeout": "10000000-0000-4000-8000-000000000003",
            "failed": "10000000-0000-4000-8000-000000000004",
        }
        self.fake.put(f"prep/{ids['malformed']}/result.json", "{not json")
        self.fake.put(f"prep/{ids['failed']}/result.json",
                      json.dumps({"schema": 1, "ok": False, "failure": "transcription_failed"}))
        self.fake.set_executions([
            execution_item("wilted-prepare-timeout", ids["timeout"], "timeout"),
            execution_item("wilted-prepare-failed", ids["failed"], "failed"),
        ])
        self.fake.put(f"prep/{ids['timeout']}/claim", "wilted-prepare-timeout")
        self.fake.put(f"prep/{ids['failed']}/claim", "wilted-prepare-failed")
        # One malformed result makes the unreadable-list answer unknown when the list itself is bad.
        self.fake.configure(rawList="not json")
        _, bad_list = self.run_worker(self.check_request([ids["unknown"]]))
        self.assertEqual(bad_list["runs"][ids["unknown"]]["state"], "unknown")
        self.assertEqual(bad_list["runs"][ids["unknown"]]["executions"], [])
        self.fake.configure(rawList=None)
        _, answer = self.run_worker(self.check_request(
            [ids["malformed"], ids["timeout"], ids["failed"]]))
        runs = answer["runs"]
        self.assertEqual((runs[ids["malformed"]]["state"], runs[ids["malformed"]]["failure"]),
                         ("failed", "cloud-result-invalid"))
        self.assertEqual((runs[ids["timeout"]]["state"], runs[ids["timeout"]]["failure"]),
                         ("failed", "run-timeout"))
        self.assertEqual((runs[ids["failed"]]["state"], runs[ids["failed"]]["failure"]),
                         ("failed", "transcription_failed"))

    def test_one_result_that_is_not_text_does_not_spoil_the_other_answers(self):
        broken, fine = "20000000-0000-4000-8000-000000000001", "20000000-0000-4000-8000-000000000002"
        self.fake.put(f"prep/{broken}/result.json", b'{"schema": 1, "ok": \xff}')
        self.fake.put(f"prep/{fine}/result.json", json.dumps(result_document(fine)))
        _, answer = self.run_worker(self.check_request([broken, fine]))
        self.assertEqual((answer["runs"][broken]["state"], answer["runs"][broken]["failure"]),
                         ("failed", "cloud-result-invalid"))
        self.assertEqual(answer["runs"][fine]["state"], "finished")

    def test_an_unreadable_list_entry_or_result_never_ends_a_run(self):
        self.fake.set_executions([execution_item("wilted-prepare-early", REQUEST_ID, "failed"),
                                  {"metadata": {"name": "wilted-prepare-late"}}])
        _, answer = self.run_worker(self.check_request([REQUEST_ID]))
        self.assertEqual(answer["runs"][REQUEST_ID]["state"], "unknown")
        self.assertEqual(len(answer["runs"][REQUEST_ID]["executions"]), 1)
        self.fake.set_executions([execution_item(EXECUTION, REQUEST_ID, "succeeded")])
        self.fake.configure(fail={"cat": "ERROR: Reauthentication failed. Key file not found."})
        _, hidden = self.run_worker(self.check_request([REQUEST_ID]))
        self.assertEqual(hidden["runs"][REQUEST_ID]["state"], "unknown")


class CollectFailureTests(CloudPrepareTestCase):
    def test_bad_download_makes_one_transfer_reports_its_bytes_and_keeps_bucket_copy(self):
        self.put_job()
        self.fake.configure(downloadPartialBytes=7)
        before = self.fake.commands().count("storage cp")
        _, answer = self.run_worker(self.collect_request())
        self.assertEqual((answer["ok"], answer["code"], answer["bytesTransferred"]), (False, "cloud-job-failed", 7))
        self.assertEqual(self.fake.commands().count("storage cp"), before + 1)
        self.assertFalse(self.output_path.exists())
        self.assertIn(f"prep/{REQUEST_ID}/ready.mp3", self.fake.objects())
        self.assertNotIn("gs://", answer["message"])
        self.assertNotIn(str(self.directory), answer["message"])
        # A corrupt download of the claimed size is a mismatch, still leaving the bucket copy.
        self.fake.configure(downloadPartialBytes=None, downloadCorrupt=True)
        before = self.fake.commands().count("storage cp")
        _, corrupt = self.run_worker(self.collect_request())
        self.assertEqual((corrupt["ok"], corrupt["code"], corrupt["bytesTransferred"]), (False, "cloud-download-invalid", len(READY)))
        self.assertEqual(self.fake.commands().count("storage cp"), before + 1)
        self.assertFalse(self.output_path.exists())
        self.assertIn(f"prep/{REQUEST_ID}/ready.mp3", self.fake.objects())

    def test_a_failed_download_of_any_kind_still_reports_its_bytes(self):
        self.put_job()
        real_run = cp._Gcloud.run

        def run(gcloud, args, **options):
            text = real_run(gcloud, args, **options)
            if args[:2] == ["storage", "cp"]:
                self.assertEqual(gcloud.env["CLOUDSDK_STORAGE_SLICED_OBJECT_DOWNLOAD_THRESHOLD"], "0")
                raise RuntimeError("unexpected")
            return text

        with mock.patch.object(cp._Gcloud, "run", run):
            answer = cp.cloud_prepare(self.collect_request())
        self.assertEqual((answer["ok"], answer["code"], answer["bytesTransferred"]),
                         (False, "cloud-job-failed", len(READY)))

    def test_a_stop_while_saving_leaves_no_output_file(self):
        self.put_job()
        with mock.patch.object(cp.TranscriptStore, "save", side_effect=SystemExit(143)):
            with self.assertRaises(SystemExit):
                cp.cloud_prepare(self.collect_request())
        self.assertFalse(self.output_path.exists())
        _, answer = self.run_worker(self.collect_request())
        self.assertTrue(answer["ok"])

    def test_collect_store_failure_removes_output_and_reports_transfer(self):
        self.put_job()
        with mock.patch.object(cp.TranscriptStore, "save", side_effect=OSError("disk full")):
            answer = cp.cloud_prepare(self.collect_request())
        self.assertEqual((answer["ok"], answer["code"], answer["bytesTransferred"]),
                         (False, "cloud-store-unavailable", len(READY)))
        self.assertFalse(self.output_path.exists())
        self.assertIn(f"prep/{REQUEST_ID}/ready.mp3", self.fake.objects())
        self.assertIn(f"prep/{REQUEST_ID}/result.json", self.fake.objects())

    def test_collect_rejects_result_mismatches_without_downloading(self):
        self.put_job(result=result_document(REQUEST_ID, imageDigest="sha256:" + "d" * 64))
        _, answer = self.run_worker(self.collect_request())
        self.assertEqual((answer["ok"], answer["code"], answer["bytesTransferred"]),
                         (False, "cloud-image-changed", 0))
        self.assertEqual(self.fake.commands().count("storage cp"), 0)
        self.put_job(result=result_document(REQUEST_ID, sourceSHA256="../../elsewhere"))
        _, unsafe = self.run_worker(self.collect_request())
        self.assertEqual((unsafe["ok"], unsafe["code"], unsafe["bytesTransferred"]),
                         (False, "cloud-result-invalid", 0))
        self.put_job(result=result_document(REQUEST_ID))
        newer = self.collect_request(cloudTranscript=self.config(imageDigest="sha256:" + "e" * 64))
        _, accepted = self.run_worker(newer)
        self.assertEqual((accepted["ok"], accepted["audioPath"]), (True, str(self.output_path)))
        self.assertIsNotNone(TranscriptStore(self.store).load(SOURCE_SHA, IMAGE_DIGEST))


class DiscardTests(CloudPrepareTestCase):
    def test_discard_before_a_late_execution_claims_discarded_and_job_renders_nothing(self):
        for relative in (f"req/{REQUEST_ID}.json", f"prep/{REQUEST_ID}/status.json",
                         f"prep/{REQUEST_ID}/ready.mp3", f"prep/{REQUEST_ID}/result.json"):
            self.fake.put(relative, "old")
        process, answer = self.run_worker(self.discard_request())
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual((answer["ok"], answer["state"], answer["executions"]),
                         (True, "discarded", []))
        self.assertEqual(self.fake.objects(), [f"prep/{REQUEST_ID}/claim"])
        self.assertEqual(self.fake.get(f"prep/{REQUEST_ID}/claim"), b"discarded")
        upload = next(text for call, text in zip(self.fake.calls(), self.fake.inputs())
                      if call[:2] == ["storage", "cp"])
        self.assertEqual(upload, "discarded")
        self.assertNotIn("discarded", " ".join(self.fake.calls()[0]))
        from Server import prepare_job

        transport = FakeBucketTransport(self.fake)
        env = {"WILTED_TRANSCRIBE_BUCKET": BUCKET, "WILTED_IMAGE_DIGEST": IMAGE_DIGEST,
               "CLOUD_RUN_EXECUTION": "wilted-prepare-late", "WILTED_MODEL_DIR": str(self.directory)}
        result = prepare_job.run(
            ["prepare", REQUEST_ID], env, transport=transport,
            fetcher=object(), engine_factory=lambda _path: self.fail("late run transcribed"),
            report=lambda _line: None, gemini_client=object())
        self.assertIsNone(result)
        self.assertEqual(transport.events, [
            ("create", f"prep/{REQUEST_ID}/claim"), ("stat", f"prep/{REQUEST_ID}/claim"),
            ("read_range", f"prep/{REQUEST_ID}/claim")])
        self.assertEqual(self.fake.objects(), [f"prep/{REQUEST_ID}/claim"])

    def test_discard_cancels_claimed_running_execution_and_is_idempotent(self):
        self.fake.set_executions([execution_item(EXECUTION, REQUEST_ID)])
        self.fake.put(f"prep/{REQUEST_ID}/claim", EXECUTION)
        self.fake.put(f"prep/{REQUEST_ID}/status.json", json.dumps({"stage": "transcribing"}))
        self.fake.put(f"req/{REQUEST_ID}.json", "request")
        _, answer = self.run_worker(self.discard_request())
        self.assertEqual((answer["ok"], answer["state"]), (True, "discarded"))
        self.assertEqual(answer["executions"][0]["state"], "cancelled")
        self.assertIsNotNone(answer["executions"][0]["completedAt"])
        cancels = [call for call in self.fake.calls() if call[:4] == ["run", "jobs", "executions", "cancel"]]
        self.assertEqual(len(cancels), 1)
        self.assertIn(EXECUTION, cancels[0])
        self.assertIn("--quiet", cancels[0])
        self.assertEqual(self.fake.objects(), [f"prep/{REQUEST_ID}/claim"])
        _, again = self.run_worker(self.discard_request())
        self.assertTrue(again["ok"])
        cancels = [call for call in self.fake.calls() if call[:4] == ["run", "jobs", "executions", "cancel"]]
        self.assertEqual(len(cancels), 1, "an already discarded claim is not cancelled again")

    def test_discard_cancels_a_claimed_execution_the_list_does_not_show_yet(self):
        self.fake.set_executions([])
        self.fake.put(f"prep/{REQUEST_ID}/claim", EXECUTION)
        self.fake.put(f"prep/{REQUEST_ID}/ready.mp3", READY)
        self.fake.configure(fail={"cancel": "ERROR: connection reset",
                                  "executions-describe": "ERROR: connection reset"})
        _, unfinished = self.run_worker(self.discard_request())
        self.assertEqual((unfinished["ok"], unfinished["code"]), (False, "discard-unfinished"))
        self.assertIn(f"prep/{REQUEST_ID}/ready.mp3", self.fake.objects())
        self.fake.configure(fail={})
        _, answer = self.run_worker(self.discard_request())
        self.assertEqual((answer["ok"], answer["state"]), (True, "discarded"))
        self.assertEqual(self.fake.commands().count("run jobs executions cancel"), 2)
        self.assertEqual(self.fake.objects(), [f"prep/{REQUEST_ID}/claim"])

    def test_discard_finishes_when_the_run_ended_before_the_cancel(self):
        for listed in (True, False):
            with self.subTest(listed=listed):
                item = execution_item(EXECUTION, REQUEST_ID)
                self.fake.set_executions([item])
                self.fake.configure(cancelFinds="succeeded", listOverride=None if listed else [])
                self.fake.put(f"prep/{REQUEST_ID}/claim", EXECUTION)
                self.fake.put(f"prep/{REQUEST_ID}/ready.mp3", READY)
                _, answer = self.run_worker(self.discard_request())
                self.assertEqual((answer["ok"], answer["state"]), (True, "discarded"))
                self.assertEqual([row["state"] for row in answer["executions"]], ["succeeded"])
                self.assertEqual(self.fake.objects(), [f"prep/{REQUEST_ID}/claim"])

    def test_discard_keeps_objects_it_was_not_allowed_to_delete(self):
        self.fake.put(f"prep/{REQUEST_ID}/ready.mp3", READY)
        self.fake.configure(fail={"delete": "ERROR: PERMISSION_DENIED: account not found"})
        _, answer = self.run_worker(self.discard_request())
        self.assertEqual((answer["ok"], answer["code"]), (False, "discard-unfinished"))

    def test_discard_unreadable_list_leaves_objects_for_a_retry(self):
        self.fake.configure(rawList="not json")
        for relative in (f"req/{REQUEST_ID}.json", f"prep/{REQUEST_ID}/status.json",
                         f"prep/{REQUEST_ID}/ready.mp3", f"prep/{REQUEST_ID}/result.json"):
            self.fake.put(relative, "keep")
        _, answer = self.run_worker(self.discard_request())
        self.assertEqual((answer["ok"], answer["code"]), (False, "discard-unfinished"))
        self.assertEqual(sorted(self.fake.objects()), sorted([
            f"req/{REQUEST_ID}.json", f"prep/{REQUEST_ID}/claim",
            f"prep/{REQUEST_ID}/status.json", f"prep/{REQUEST_ID}/ready.mp3",
            f"prep/{REQUEST_ID}/result.json"]))
        self.fake.configure(rawList=None)
        _, retried = self.run_worker(self.discard_request())
        self.assertEqual((retried["ok"], retried["state"]), (True, "discarded"))
        self.assertEqual(self.fake.objects(), [f"prep/{REQUEST_ID}/claim"])


class BoundaryTests(CloudPrepareTestCase):
    def test_timeout_formula_and_constants(self):
        self.assertEqual([cloud_prepare_task_timeout_seconds(seconds)
                          for seconds in (600, 3600, 4 * 3600)], [2160, 3360, 8040])
        self.assertEqual(CLOUD_PREPARE_MODEL_USD_PER_MILLION_INPUT, 1.50)
        self.assertEqual(CLOUD_PREPARE_MODEL_USD_PER_MILLION_OUTPUT, 7.50)
        self.assertEqual(CLOUD_PREPARE_TOKENS_PER_AUDIO_SECOND, 16)
        self.assertEqual(CLOUD_PREPARE_MAX_OUTPUT_TOKENS, 8192)
        self.assertEqual(CLOUD_TRANSFER_USD_PER_GIB, 0.12)
        self.assertEqual(CLOUD_PREPARE_MAX_SOURCE_BYTES, 262_144_000)

    def test_terminated_start_or_check_sends_no_cancel(self):
        self.fake.configure(delay={"execute": 15.0})
        start = self.start_worker(self.start_request())
        self.assertTrue(self.wait_for_call(["run", "jobs", "execute"]), "start never reached execute")
        start.terminate()
        start.wait(timeout=6)
        self.assertNotIn("run jobs executions cancel", self.fake.commands())
        self.fake.configure(delay={"executions-list": 15.0})
        before = self.fake.commands().count("run jobs executions list")
        check = self.start_worker(self.check_request([REQUEST_ID]))
        deadline = time.monotonic() + 6.0
        while time.monotonic() < deadline and self.fake.commands().count(
                "run jobs executions list") == before:
            time.sleep(0.02)
        self.assertEqual(self.fake.commands().count("run jobs executions list"), before + 1)
        check.terminate()
        check.wait(timeout=6)
        self.assertNotIn("run jobs executions cancel", self.fake.commands())

    def test_address_and_mac_paths_never_reach_gcloud_args_progress_or_error(self):
        marker = "ADDRMARKER7f3a"
        mac_dir = self.directory / "mac-path-marker-61b2"
        mac_dir.mkdir()
        result_path = mac_dir / "start-result.json"
        request = self.start_request(
            resultPath=str(result_path),
            prepareRequest=self.prepare_request(
                enclosureAddress=f"https://media.example.test/episode.mp3?token={marker}"))
        process, answer = self.run_worker(request)
        self.assertEqual((process.returncode, answer["ok"]), (0, True))
        self.assertNotIn(marker, process.stderr)
        self.assertNotIn("mac-path-marker-61b2", process.stderr)
        for call, text in zip(self.fake.calls(), self.fake.inputs()):
            self.assertNotIn(marker, " ".join(call))
            self.assertNotIn("mac-path-marker-61b2", " ".join(call))
            self.assertNotIn(str(self.directory), " ".join(call))
            if marker in text:
                self.assertEqual(call[:2], ["storage", "cp"])
        self.assertEqual(sum(marker in text for text in self.fake.inputs()), 1)
        self.assertNotIn(marker, result_path.read_text())
        self.assertNotIn(str(mac_dir), result_path.read_text())
        self.assertEqual([path.name for path in mac_dir.iterdir()], [result_path.name])
        # A failure message is fixed text and never carries gcloud output or paths.
        self.fake.configure(
            deployedImage=f"us-docker.pkg.dev/wilted-test/wilted/prepare@{'sha256:' + 'b' * 64}")
        process, changed = self.run_worker(request)
        self.assertEqual((changed["ok"], changed["code"]), (False, "cloud-image-changed"))
        self.assertNotIn(marker, json.dumps(changed))
        self.assertNotIn("mac-path-marker-61b2", json.dumps(changed))
        self.assertNotIn("gs://", json.dumps(changed))
        self.assertNotIn(marker, process.stderr)
        self.fake.configure(
            deployedImage=f"us-docker.pkg.dev/wilted-test/wilted/transcribe@{IMAGE_DIGEST}",
            fail={"upload": f"ERROR: denied gs://{BUCKET}/req/x {marker}", "cat": "ERROR: denied"})
        process, denied = self.run_worker(self.start_request(request_id="0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5e"))
        self.assertEqual((denied["ok"], denied["submitted"], denied["code"]),
                         (False, False, "cloud-job-failed"))
        for text in (json.dumps(denied), process.stderr):
            self.assertNotIn("gs://", text)
            self.assertNotIn(marker, text)
            self.assertNotIn("mac-path-marker-61b2", text)
            self.assertNotIn(str(self.directory), text)


if __name__ == "__main__":
    unittest.main()
