"""A fake ``gcloud`` executable for the cloud transcript tests.

``FakeGcloud`` writes a Python script named ``gcloud`` and a state directory. The script
answers exactly the commands ``cloud_transcript`` issues, and keeps the "bucket" as plain
files, so a test can assert that no object was left behind. It never touches a network.

The JSON it prints follows the Cloud Run Admin v1 resource shapes the spike's execution
receipts showed: an ``Execution`` with ``metadata.name``, ``status.startTime``,
``status.completionTime``, ``status.conditions[]`` (``Completed`` True/False/Unknown) and the
succeeded/failed/cancelled counts, and a ``Job`` whose image sits at
``spec.template.spec.template.spec.containers[0].image``.
"""
from __future__ import annotations

import json
import stat
import sys
from pathlib import Path

from wilted_worker.constants import CLOUD_MODEL_HASHES as MODEL_HASHES

IMAGE_DIGEST = "sha256:" + "a" * 64
IMAGE = f"us-docker.pkg.dev/wilted-test/wilted/transcribe@{IMAGE_DIGEST}"
BUCKET = "wilted-transcribe-test"
START = "2026-12-18T20:30:00.250000Z"

_SCRIPT = r'''#!{python}
import datetime, hashlib, json, pathlib, shutil, sys

STATE = pathlib.Path({state!r})
args = sys.argv[1:]
scenario = json.loads((STATE / "scenario.json").read_text())
with (STATE / "calls.jsonl").open("a") as handle:
    handle.write(json.dumps(args) + "\n")


def fail(key):
    message = scenario.get("fail", {{}}).get(key)
    if message is not None:
        sys.stderr.write(message + "\n")
        sys.exit(1)


def option(prefix):
    return next((a[len(prefix):] for a in args if a.startswith(prefix)), None)


def bucket_path(uri):
    assert uri.startswith("gs://" + scenario["bucket"] + "/"), uri
    return STATE / "bucket" / uri[len("gs://" + scenario["bucket"] + "/"):]


def timestamp(offset=0.0):
    start = datetime.datetime.fromisoformat(scenario["start"].replace("Z", "+00:00"))
    return (start + datetime.timedelta(seconds=offset)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def execution(name, phase):
    status = {{"startTime": timestamp(), "runningCount": 1, "conditions": [
        {{"type": "Completed", "status": "Unknown", "reason": "ResourcesNotReady",
          "message": "Waiting for the task to finish"}},
        {{"type": "ResourcesAvailable", "status": "True", "lastTransitionTime": timestamp()}}]}}
    if phase != "running":
        ok = phase == "succeeded"
        done = {{"type": "Completed", "status": "True" if ok else "False",
                 "lastTransitionTime": timestamp(scenario["runSeconds"])}}
        if not ok:
            done["reason"] = "DeadlineExceeded" if phase == "timeout" else "ContainerFailed"
            done["message"] = ("The execution exceeded the task timeout" if phase == "timeout"
                               else "Task failed with exit code 2")
        status = {{"startTime": timestamp(), "completionTime": timestamp(scenario["runSeconds"]),
                  "conditions": [done], "succeededCount": 1 if ok else 0,
                  "failedCount": 0 if ok else 1, "cancelledCount": 1 if phase == "cancelled" else 0}}
        if phase == "cancelled":
            status["failedCount"] = 0
        # Like Cloud Run (proto3 JSON), omit every count that is zero.
        for key in ("succeededCount", "failedCount", "cancelledCount"):
            if status[key] == 0:
                del status[key]
    return {{"apiVersion": "run.googleapis.com/v1", "kind": "Execution",
            "metadata": {{"name": name, "namespace": "123456789012",
                         "labels": {{"run.googleapis.com/job": "wilted-transcribe"}}}},
            "spec": {{"taskCount": 1, "parallelism": 1}}, "status": status}}


if args[:3] == ["run", "jobs", "describe"]:
    fail("jobs-describe")
    print(json.dumps({{"apiVersion": "run.googleapis.com/v1", "kind": "Job",
        "metadata": {{"name": args[3]}},
        "spec": {{"template": {{"spec": {{"template": {{"spec": {{"containers": [
            {{"image": scenario["deployedImage"]}}]}}}}}}}}}}}}))
elif args[:3] == ["run", "jobs", "execute"]:
    fail("execute")
    request_id, sha, size, seconds = option("--args=").split(",")
    name = scenario["executionName"]
    # The execution exists from here on, as in Cloud Run, whatever the reply to us turns out to be.
    if scenario.get("executeReply") != "never-created":
        registry = STATE / "executions.json"
        listed = json.loads(registry.read_text()) if registry.exists() else []
        listed.append({{"metadata": {{"name": name, "creationTimestamp": timestamp(1)}},
            "spec": {{"template": {{"spec": {{"containers": [{{"args": option("--args=").split(","),
                "env": [{{"name": "WILTED_REQUEST_ID", "value": option("--update-env-vars=WILTED_REQUEST_ID=")}}]}}]}}}}}}}})
        (STATE / "executions.json").write_text(json.dumps(listed))
    if scenario.get("executeReply") in ("lost", "never-created"):
        sys.stderr.write("ERROR: connection reset while starting the execution\n")
        sys.exit(1)
    if scenario.get("executeReply") == "garbled":
        print("not json")
        sys.exit(0)
    (STATE / "polls").write_text("0")
    source = STATE / "bucket" / "in" / (request_id + ".raw")
    phases = scenario["phases"]
    if phases[-1] == "succeeded":
        data = source.read_bytes()
        assert hashlib.sha256(data).hexdigest() == sha and len(data) == int(size)
        duration = float(seconds)
        cues = scenario.get("cues") or [
            {{"id": i, "start": round(i * duration / 3, 3), "end": round((i + 1) * duration / 3 - 0.5, 3),
             "text": "cloud cue %d" % i}} for i in range(3)]
        document = {{"schema": 1, "requestID": request_id, "sha256": sha, "byteCount": int(size),
                    "durationSeconds": duration, "cues": cues,
                    "counters": {{"audioSeconds": duration, "transcribeSeconds": 31.2, "peakMemoryBytes": 2000000000}},
                    "modelHashes": scenario["modelHashes"],
                    "imageDigest": scenario["deployedImage"].split("@")[1]}}
        for key, value in scenario.get("document", {{}}).items():
            if value is None:
                document.pop(key, None)
            else:
                document[key] = value
        target = STATE / "bucket" / "out" / (request_id + ".json")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(json.dumps(document))
    print(json.dumps(execution(name, "running")))
elif args[:4] == ["run", "jobs", "executions", "describe"]:
    fail("executions-describe")
    polls = int((STATE / "polls").read_text())
    (STATE / "polls").write_text(str(polls + 1))
    phases = scenario["phases"]
    print(json.dumps(execution(args[4], phases[min(polls, len(phases) - 1)])))
elif args[:4] == ["run", "jobs", "executions", "list"]:
    fail("executions-list")
    if scenario.get("rawList") is not None:
        print(scenario["rawList"])
    else:
        file = STATE / "executions.json"
        print(json.dumps(scenario.get("listOverride") or (json.loads(file.read_text()) if file.exists() else [])))
elif args[:4] == ["run", "jobs", "executions", "cancel"]:
    fail("cancel")
elif args[:2] == ["storage", "cp"]:
    source, destination = args[2], args[3]
    if destination.startswith("gs://"):
        fail("upload")
        target = bucket_path(destination)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
    else:
        fail("download")
        if not bucket_path(source).exists():
            sys.stderr.write("ERROR: The following URLs matched no objects or files:\n" + source + "\n")
            sys.exit(1)
        shutil.copyfile(bucket_path(source), destination)
elif args[:2] == ["storage", "rm"]:
    fail("delete")
    target = bucket_path(args[2])
    if not target.exists():
        sys.stderr.write("ERROR: The following URLs matched no objects or files:\n" + args[2] + "\n")
        sys.exit(1)
    target.unlink()
else:
    sys.stderr.write("fake gcloud: unsupported command " + " ".join(args) + "\n")
    sys.exit(64)
'''


class FakeGcloud:
    """A scripted ``gcloud`` plus its call log and file-backed bucket."""

    def __init__(self, root: Path, **scenario) -> None:
        self.state = root / "fake-gcloud-state"
        (self.state / "bucket").mkdir(parents=True)
        self.path = root / "gcloud"
        self.path.write_text(_SCRIPT.format(python=sys.executable, state=str(self.state)))
        self.path.chmod(self.path.stat().st_mode | stat.S_IXUSR)
        self.scenario = {
            "bucket": BUCKET, "deployedImage": IMAGE, "executionName": "wilted-transcribe-x7k2p",
            "phases": ["running", "running", "succeeded"], "runSeconds": 120.5, "start": START,
            "modelHashes": dict(MODEL_HASHES), "fail": {}, "document": {},
        }
        self.configure(**scenario)

    def configure(self, **changes) -> None:
        self.scenario.update(changes)
        (self.state / "scenario.json").write_text(json.dumps(self.scenario))

    def calls(self) -> list[list[str]]:
        log = self.state / "calls.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def commands(self) -> list[str]:
        """The first words of every call, e.g. ``storage cp`` or ``run jobs execute``."""
        return [" ".join(call[: 4 if call[:3] == ["run", "jobs", "executions"] else 3 if call[0] == "run" else 2])
                for call in self.calls()]

    def objects(self) -> list[str]:
        root = self.state / "bucket"
        return sorted(str(path.relative_to(root)) for path in root.rglob("*") if path.is_file())
