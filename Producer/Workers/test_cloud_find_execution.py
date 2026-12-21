"""``findExecution``: does an execution carry this request ID? Fake gcloud only, no Google Cloud.

The shape of the real ``gcloud run jobs executions list --format=json`` output is unverified:
these tests use the documented fixture shape (the fake's), and every other shape must be
``unknown``, which never releases a reservation.
"""
from __future__ import annotations

import io
import json
from contextlib import redirect_stderr

from wilted_worker import cloud_transcript as ct
from wilted_worker.cloud_find_execution import CLOCK_SLACK_S, cloud_reconcile
from wilted_worker.reporting import WorkerError
from worker_test_fake_gcloud import START
from worker_test_support import synthetic_render, wp
from test_cloud_retry_safety import records
from test_cloud_transcript import AUDIO_SECONDS, CloudTestCase

REQUEST_ID = "123e4567-e89b-42d3-a456-426614174000"
STARTED = ct._parse_time(START)


def execution(name="wilted-transcribe-x7k2p", created="2026-12-18T20:30:05.000000Z", args=(REQUEST_ID, "s", "1", "2"), env=None):
    container = {"image": "x"}
    if args is not None:
        container["args"] = list(args)
    if env is not None:
        container["env"] = env
    return {"metadata": {"name": name, "creationTimestamp": created},
            "spec": {"template": {"spec": {"containers": [container]}}}}


class FindExecutionTests(CloudTestCase):
    def find(self, request_id=REQUEST_ID, started=STARTED, **extra):
        request = {**self.request(), "operation": "cloud-reconcile", "mode": "findExecution",
                   "requestID": request_id, **extra}
        if started is not None:
            request["startedAt"] = started
        with redirect_stderr(io.StringIO()) as buffer:
            answer = cloud_reconcile(request)
        return answer, records(buffer.getvalue())

    def test_a_lost_execute_reply_is_found_by_the_request_id_in_the_args(self):
        self.fake.configure(executeReply="lost")
        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with self.assertRaises(WorkerError):
                wp.run(self.request())
        request_id = next(r for r in records(buffer.getvalue()) if r["stage"] == "cloud.run")["requestID"]
        answer, seen = self.find(request_id)
        self.assertEqual((answer["outcome"], answer["executionName"]), ("found", "wilted-transcribe-x7k2p"))
        found = next(r for r in seen if r["stage"] == "cloud.found")
        self.assertEqual((found["executionName"], found["requestID"]), ("wilted-transcribe-x7k2p", request_id))
        listed = next(call for call in self.fake.calls() if call[:4] == ["run", "jobs", "executions", "list"])
        self.assertIn("--job", listed)
        self.assertEqual(self.fake.commands().count("run jobs execute"), 1, "finding never submits")

    def test_an_execution_that_was_never_created_is_absent(self):
        self.fake.configure(executeReply="never-created")
        with redirect_stderr(io.StringIO()) as buffer, synthetic_render(AUDIO_SECONDS):
            with self.assertRaises(WorkerError):
                wp.run(self.request())
        request_id = next(r for r in records(buffer.getvalue()) if r["stage"] == "cloud.run")["requestID"]
        answer, seen = self.find(request_id)
        self.assertEqual(answer["outcome"], "absent")
        self.assertIn("cloud.absent", [r["stage"] for r in seen])

    def test_the_environment_variable_matches_when_the_args_are_not_readable(self):
        env = [{"name": "WILTED_REQUEST_ID", "value": REQUEST_ID}]
        self.fake.configure(listOverride=[execution(args=None, env=env)])
        self.assertEqual(self.find()[0]["outcome"], "found")

    def test_an_empty_list_and_other_readable_executions_are_absent(self):
        self.fake.configure(listOverride=[])
        self.assertEqual(self.find()[0]["outcome"], "absent")
        other = execution(args=("aaaaaaaa-e89b-42d3-a456-426614174000", "s", "1", "2"))
        self.fake.configure(listOverride={"items": [other]})
        self.assertEqual(self.find()[0]["outcome"], "absent")

    def test_an_old_execution_without_args_does_not_make_the_answer_unknown(self):
        old = execution(args=None, created="2026-12-01T00:00:00.000000Z")
        self.fake.configure(listOverride=[old])
        self.assertEqual(self.find()[0]["outcome"], "absent")
        self.assertGreater(CLOCK_SLACK_S, 0)

    def test_anything_unreadable_is_unknown_and_never_absent(self):
        cases = {
            "not json": "this is not json",
            "an object that is not a list": json.dumps({"executions": []}),
            "a newer execution without args": json.dumps([execution(args=None)]),
            "a newer execution with no creation time": json.dumps([execution(created="soon", args=None)]),
            "an entry with no usable name": json.dumps([{"metadata": {}}]),
            "a string entry": json.dumps(["wilted-transcribe-x7k2p"]),
        }
        for label, raw in cases.items():
            with self.subTest(label):
                self.fake.configure(rawList=raw)
                answer, seen = self.find()
                self.assertEqual(answer["outcome"], "unknown")
                self.assertIn("cloud.unknown", [r["stage"] for r in seen])

    def test_a_gcloud_failure_or_a_missing_start_time_is_unknown(self):
        self.fake.configure(fail={"executions-list": "ERROR: (gcloud.run.jobs.executions.list) PERMISSION_DENIED"})
        self.assertEqual(self.find()[0]["outcome"], "unknown")
        self.fake.configure(fail={}, listOverride=[execution(args=None, created="2026-12-01T00:00:00.000000Z")])
        self.assertEqual(self.find(started=None)[0]["outcome"], "unknown")

    def test_a_bad_request_is_typed(self):
        for change in ({"requestID": "not-an-id"}, {"mode": "other"}):
            with self.subTest(change), self.assertRaises(WorkerError) as raised:
                cloud_reconcile({**self.request(), "operation": "cloud-reconcile", "mode": "findExecution",
                                 "requestID": REQUEST_ID, **change})
            self.assertEqual(raised.exception.code, "invalid-request")
