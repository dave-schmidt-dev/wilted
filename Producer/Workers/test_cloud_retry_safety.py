"""Row 20: what the cloud worker reports so the app can reconcile before any Cloud retry.

Fake gcloud only. Covers the request ID on ``cloud.run``, ``cloud.submit-unconfirmed``, a paid
result kept until a save and reused by ``reuseRequestID``, and a decode failure that is never a
Cloud fault.
"""
from __future__ import annotations

import io
import json
import sys
from contextlib import redirect_stderr
from unittest import mock

from wilted_worker import cloud_transcript as ct
from wilted_worker.reporting import WorkerError
from worker_test_fake_gcloud import IMAGE_DIGEST
from worker_test_support import synthetic_render, wp
from test_cloud_transcript import AUDIO_SECONDS, CloudTestCase


def records(stderr):
    """The structured progress records a run wrote."""
    return [json.loads(line) for line in stderr.splitlines() if line.startswith("{")]


class RetrySafetyTests(CloudTestCase):
    """Row 20: what the worker reports so the app can reconcile before any Cloud retry."""

    def failed_run(self, **scenario):
        self.fake.configure(**scenario)
        with self.assertRaises(WorkerError) as raised:
            self.run_request(self.request())
        return raised.exception

    def stderr_of(self, request):
        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            try:
                wp.run(request)
            except WorkerError:
                pass
        return records(buffer.getvalue())

    def test_cloud_run_carries_the_request_id_and_sources_before_execute(self):
        seen = []
        real = ct._Gcloud.run

        def run(gcloud, args, **kwargs):
            if args[:3] == ["run", "jobs", "execute"]:
                seen.append(records(sys.stderr.getvalue()))
            return real(gcloud, args, **kwargs)

        with mock.patch.object(ct._Gcloud, "run", run):
            result, _ = self.run_request(self.request())
        started = next(r for r in seen[0] if r["stage"] == "cloud.run")
        self.assertEqual(started["requestID"], result["cloud"]["requestID"])
        detail = json.loads(started["detail"])
        self.assertEqual((detail["sourceHash"], detail["imageDigest"]), ("sha256:source-one", IMAGE_DIGEST))
        execute = next(call for call in self.fake.calls() if call[:3] == ["run", "jobs", "execute"])
        self.assertIn(f"--update-env-vars=WILTED_REQUEST_ID={started['requestID']}", execute)

    def test_a_lost_execute_reply_is_unconfirmed_with_the_same_request_id(self):
        self.fake.configure(executeReply="lost")
        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with self.assertRaises(WorkerError):
                wp.run(self.request())
        seen = records(buffer.getvalue())
        stages = [r["stage"] for r in seen]
        self.assertNotIn("cloud.submitted", stages)
        run = next(r for r in seen if r["stage"] == "cloud.run")
        unconfirmed = next(r for r in seen if r["stage"] == "cloud.submit-unconfirmed")
        self.assertEqual(unconfirmed["requestID"], run["requestID"])
        self.assertLess(stages.index("cloud.run"), stages.index("cloud.submit-unconfirmed"))
        self.assertEqual(self.fake.objects(), [], "nothing was paid for yet, so nothing is kept")

    def test_a_garbled_execute_reply_is_unconfirmed(self):
        self.fake.configure(executeReply="garbled")
        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with self.assertRaises(WorkerError) as raised:
                wp.run(self.request())
        self.assertEqual(raised.exception.code, "cloud-result-invalid")
        self.assertIn("cloud.submit-unconfirmed", [r["stage"] for r in records(buffer.getvalue())])

    def test_a_quit_during_execute_still_leaves_the_request_id_and_unconfirmed(self):
        real = ct._Gcloud.run

        def run(gcloud, args, **kwargs):
            if args[:3] == ["run", "jobs", "execute"]:
                raise SystemExit(143)
            return real(gcloud, args, **kwargs)

        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with mock.patch.object(ct._Gcloud, "run", run), self.assertRaises(SystemExit):
                wp.run(self.request())
        stages = {r["stage"]: r for r in records(buffer.getvalue())}
        self.assertIn("requestID", stages["cloud.run"])
        self.assertEqual(stages["cloud.submit-unconfirmed"]["requestID"], stages["cloud.run"]["requestID"])

    def test_a_decode_timeout_is_never_a_cloud_fault(self):
        def decode(_audio, scratch):
            return ct._bounded(["sleep", "5"], timeout=0.2, stage="cloud.decode", failure="audio-decode-failed")

        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with mock.patch.object(ct, "_prepare_pcm", decode), self.assertRaises(WorkerError) as raised:
                wp.run(self.request())
        self.assertEqual(raised.exception.code, "audio-decode-failed")
        stages = [r["stage"] for r in records(buffer.getvalue())]
        for cloud_stage in ("cloud.run", "cloud.submitted", "cloud.submit-unconfirmed", "cloud.execution"):
            self.assertNotIn(cloud_stage, stages)
        self.assertEqual(self.fake.commands(), ["run jobs describe"])

    def test_a_paid_result_survives_a_local_save_failure_and_a_retry_reuses_it_without_a_second_submit(self):
        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with mock.patch.object(ct.TranscriptStore, "save", side_effect=OSError("disk full")):
                with self.assertRaises(WorkerError) as raised:
                    wp.run(self.request())
        self.assertEqual(raised.exception.code, "cloud-store-unavailable")
        seen = records(buffer.getvalue())
        stages = [r["stage"] for r in seen]
        self.assertNotIn("cloud.saved", stages)
        execution = json.loads(next(r for r in seen if r["stage"] == "cloud.execution")["detail"])
        self.assertEqual(execution["state"], "succeeded")
        request_id = execution["requestID"]
        self.assertEqual(self.fake.objects(), [f"out/{request_id}.json"], "the paid output stays, the input goes")
        self.assertEqual(self.stored_files(), [])
        from wilted_worker.cloud_find_execution import cloud_reconcile
        before = self.fake.commands().count("run jobs execute")
        with redirect_stderr(io.StringIO()) as again:
            answer = cloud_reconcile({**self.request(), "operation": "cloud-reconcile",
                                      "mode": "reuseRequestID", "requestID": request_id})
        self.assertEqual(answer["outcome"], "saved")
        self.assertEqual(self.fake.commands().count("run jobs execute"), before, "no second submit")
        self.assertEqual(self.fake.commands().count("run jobs execute"), 1)
        self.assertEqual(self.fake.objects(), [])
        self.assertIn("cloud.saved", [r["stage"] for r in records(again.getvalue())])
        saved = ct.TranscriptStore(self.store).load("sha256:source-one", IMAGE_DIGEST)
        self.assertEqual([s.text for s in saved], ["cloud cue 0", "cloud cue 1", "cloud cue 2"])
        run, _ = self.run_request(self.request())
        self.assertEqual(self.fake.commands().count("run jobs execute"), 1, "the retry reads the saved transcript")

    def test_the_output_is_deleted_only_after_a_save(self):
        order = []
        real_save, real_delete = ct.TranscriptStore.save, ct._delete_objects

        def save(*args, **kwargs):
            order.append("save")
            return real_save(*args, **kwargs)

        def delete(gcloud, request_id, timeout, prefixes=("in", "out")):
            order.append("delete " + "+".join(prefixes))
            return real_delete(gcloud, request_id, timeout, prefixes)

        with mock.patch.object(ct.TranscriptStore, "save", save), mock.patch.object(ct, "_delete_objects", delete):
            self.run_request(self.request())
        self.assertEqual(order, ["delete in", "save", "delete out"])

    def test_a_failed_execution_leaves_no_output_to_keep(self):
        self.fake.configure(phases=["running", "failed"])
        with self.assertRaises(WorkerError):
            self.run_request(self.request())
        self.assertEqual(self.fake.objects(), [])

    def test_reuse_refuses_a_result_for_other_audio_and_deletes_it(self):
        from wilted_worker.cloud_find_execution import cloud_reconcile
        self.fake.configure(document={"sha256": "0" * 64})
        with mock.patch.object(ct.TranscriptStore, "save", side_effect=OSError("disk full")), \
                redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with self.assertRaises(WorkerError) as raised:
                wp.run(self.request())
        self.assertEqual(raised.exception.code, "cloud-result-invalid")
        self.assertEqual(self.fake.objects(), [], "a result that can never validate is not kept")
        request_id = next(r for r in records(buffer.getvalue()) if r["stage"] == "cloud.run")["requestID"]
        with redirect_stderr(io.StringIO()):
            answer = cloud_reconcile({**self.request(), "operation": "cloud-reconcile",
                                      "mode": "reuseRequestID", "requestID": request_id})
        self.assertEqual(answer["outcome"], "missing")
        self.assertEqual(self.stored_files(), [])

    def test_reuse_of_an_expired_object_is_missing_and_a_decode_failure_is_not_a_cloud_fault(self):
        from wilted_worker.cloud_find_execution import cloud_reconcile
        request = {**self.request(), "operation": "cloud-reconcile", "mode": "reuseRequestID",
                   "requestID": "123e4567-e89b-42d3-a456-426614174000"}
        with redirect_stderr(io.StringIO()):
            self.assertEqual(cloud_reconcile(request)["outcome"], "missing")
            with mock.patch.object(ct, "_prepare_pcm", side_effect=WorkerError("audio-decode-failed", "bad")):
                with self.assertRaises(WorkerError) as raised:
                    cloud_reconcile(request)
        self.assertEqual(raised.exception.code, "audio-decode-failed")
        self.assertEqual(self.fake.commands().count("run jobs execute"), 0)
