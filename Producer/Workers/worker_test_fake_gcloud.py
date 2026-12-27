"""A fake ``gcloud`` executable for the cloud prepare and transcript tests.

``FakeGcloud`` writes a Python script named ``gcloud`` and a state directory. The script
answers the commands the worker issues, keeps the "bucket" as plain files, records each
call's arguments and standard input separately, and never touches a network.

The JSON it prints follows the Cloud Run Admin v1 resource shapes the spike's execution
receipts showed: an ``Execution`` with ``metadata.name``, ``status.startTime``,
``status.completionTime``, ``status.conditions[]`` (``Completed`` True/False/Unknown) and the
succeeded/failed/cancelled counts, and a ``Job`` whose image sits at
``spec.template.spec.template.spec.containers[0].image``.
"""
from __future__ import annotations

import hashlib
import json
import stat
import sys
from datetime import datetime, timezone
from pathlib import Path

from wilted_worker.constants import CLOUD_MODEL_HASHES as MODEL_HASHES

IMAGE_DIGEST = "sha256:" + "a" * 64
IMAGE = f"us-docker.pkg.dev/wilted-test/wilted/transcribe@{IMAGE_DIGEST}"
BUCKET = "wilted-transcribe-test"
START = "2026-12-18T20:30:00.250000Z"
SOURCE_SHA = "a" * 64
READY = b"ready-mp3-bytes" * 24


def iso(epoch: float | None) -> str | None:
    if epoch is None:
        return None
    return datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def result_document(request_id: str, **overrides) -> dict:
    document = {
        "schema": 1, "ok": True, "requestID": request_id, "sourceSHA256": SOURCE_SHA,
        "byteCount": 1000, "audioSeconds": 90.0,
        "cues": [{"id": 0, "start": 0.0, "end": 10.0, "text": "hello"},
                 {"id": 1, "start": 10.0, "end": 20.0, "text": "world"}],
        "modelHashes": dict(MODEL_HASHES), "imageDigest": IMAGE_DIGEST,
        "usage": [{"request": "ads"}], "unansweredRequests": 0,
        "output": {"sha256": hashlib.sha256(READY).hexdigest(),
                   "byteCount": len(READY), "changed": True},
    }
    document.update(overrides)
    return document


def execution_item(name: str, request_id: str, state: str = "running",
                   created: float = 1_000.0, started: float = 1_001.0,
                   completed: float | None = None) -> dict:
    conditions = [{"type": "Completed", "status": "Unknown"}]
    counts = {}
    if state == "succeeded":
        conditions = [{"type": "Completed", "status": "True"}]
        counts, completed = {"succeededCount": 1}, completed or started + 10.0
    elif state == "failed":
        conditions = [{"type": "Completed", "status": "False",
                       "reason": "ContainerFailed", "message": "Task failed"}]
        counts, completed = {"failedCount": 1}, completed or started + 10.0
    elif state == "timeout":
        conditions = [{"type": "Completed", "status": "False",
                       "reason": "DeadlineExceeded", "message": "The execution exceeded the task timeout"}]
        counts, completed = {"failedCount": 1}, completed or started + 10.0
    elif state == "cancelled":
        conditions = [{"type": "Completed", "status": "False",
                       "reason": "Cancelled", "message": "The execution was cancelled"}]
        counts, completed = {"cancelledCount": 1}, completed or started + 10.0
    return {
        "metadata": {"name": name, "creationTimestamp": iso(created)},
        "status": {"startTime": iso(started), "completionTime": iso(completed),
                   "conditions": conditions, **counts},
        "spec": {"template": {"spec": {"containers": [{
            "args": ["prepare", request_id],
            "env": [{"name": "WILTED_REQUEST_ID", "value": request_id}]}]}}},
    }

_SCRIPT = r'''#!{python}
import datetime, hashlib, json, os, pathlib, shutil, sys, time

STATE = pathlib.Path({state!r})
args = sys.argv[1:]
scenario = json.loads((STATE / "scenario.json").read_text())
try:
    standard_input = sys.stdin.read()
except Exception:
    standard_input = ""
with (STATE / "calls.jsonl").open("a") as handle:
    handle.write(json.dumps(args) + "\n")
with (STATE / "inputs.jsonl").open("a") as handle:
    handle.write(json.dumps(standard_input) + "\n")


def fail_any(*keys):
    failures = scenario.get("fail", {{}})
    for key in keys:
        message = failures.get(key)
        if message is not None:
            sys.stderr.write(message + "\n")
            sys.exit(1)


def fail(key):
    fail_any(key)


def delay_any(*keys):
    delays = scenario.get("delay", {{}})
    for key in keys:
        seconds = delays.get(key)
        if seconds:
            time.sleep(float(seconds))
            return


def option(prefix):
    return next((a[len(prefix):] for a in args if a.startswith(prefix)), None)


def object_name(uri):
    prefix = "gs://" + scenario["bucket"] + "/"
    assert uri.startswith(prefix), uri
    return uri[len(prefix):]


def bucket_path(uri):
    return STATE / "bucket" / object_name(uri)


def role(name):
    if name.startswith("req/"):
        return "request"
    if name.endswith("/claim"):
        return "claim"
    if name.endswith("/status.json"):
        return "status"
    if name.endswith("/result.json"):
        return "result"
    if name.endswith("/ready.mp3"):
        return "ready"
    return "object"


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
            done["reason"] = ("DeadlineExceeded" if phase == "timeout"
                              else "Cancelled" if phase == "cancelled" else "ContainerFailed")
            done["message"] = ("The execution exceeded the task timeout" if phase == "timeout"
                               else "The execution was cancelled" if phase == "cancelled"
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


def listed_execution(name, call_args, env_value):
    item = execution(name, "running")
    item["metadata"]["creationTimestamp"] = timestamp(1)
    item["spec"] = {{"taskCount": 1, "parallelism": 1,
        "template": {{"spec": {{"template": {{"spec": {{"containers": [
            {{"image": scenario["deployedImage"], "args": call_args,
              "env": [{{"name": "WILTED_REQUEST_ID", "value": env_value}}]}}]}}}}}}}}}}
    return item


if args[:3] == ["run", "jobs", "describe"]:
    delay_any("jobs-describe")
    fail("jobs-describe")
    print(json.dumps({{"apiVersion": "run.googleapis.com/v1", "kind": "Job",
        "metadata": {{"name": args[3]}},
        "spec": {{"template": {{"spec": {{"template": {{"spec": {{"containers": [
            {{"image": scenario["deployedImage"]}}]}}}}}}}}}}}}))
elif args[:3] == ["run", "jobs", "execute"]:
    delay_any("execute")
    fail("execute")
    raw_args = option("--args=") or ""
    parts = raw_args.split(",") if raw_args else []
    is_prepare = parts[:1] == ["prepare"] and len(parts) == 2
    env_value = option("--update-env-vars=WILTED_REQUEST_ID=") or ""
    request_id = parts[1] if is_prepare else (parts[0] if parts else "")
    name = scenario["executionName"]
    # The execution exists from here on, as in Cloud Run, whatever the reply to us turns out to be.
    if scenario.get("executeReply") != "never-created":
        registry = STATE / "executions.json"
        listed = json.loads(registry.read_text()) if registry.exists() else []
        listed.append(listed_execution(name, parts, env_value))
        registry.write_text(json.dumps(listed))
    if not is_prepare and scenario.get("executeReply") != "never-created":
        source = STATE / "bucket" / "in" / (request_id + ".raw")
        phases = scenario["phases"]
        if phases[-1] == "succeeded" or scenario.get("prewriteResult"):
            data = source.read_bytes()
            sha, size, seconds = parts[1], parts[2], parts[3]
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
    if scenario.get("executeReply") in ("lost", "never-created"):
        sys.stderr.write("ERROR: connection reset while starting the execution\n")
        sys.exit(1)
    if scenario.get("executeReply") == "garbled":
        print("not json")
        sys.exit(0)
    if not is_prepare:
        (STATE / "polls").write_text("0")
    print(json.dumps(execution(name, "running")))
elif args[:4] == ["run", "jobs", "executions", "describe"]:
    delay_any("executions-describe")
    fail("executions-describe")
    if scenario.get("describeReply") == "lost":
        sys.stderr.write("ERROR: connection reset while describing the execution\n")
        sys.exit(1)
    if scenario.get("describeReply") == "garbled":
        print("not json")
        sys.exit(0)
    if not (STATE / "polls").exists():
        registry = STATE / "executions.json"
        listed = json.loads(registry.read_text()) if registry.exists() else []
        item = next((i for i in listed if i.get("metadata", {{}}).get("name") == args[4]), None)
        if item is None:
            sys.stderr.write("ERROR: (gcloud.run.jobs.executions.describe) Cannot find execution [%s].\n" % args[4])
            sys.exit(1)
        print(json.dumps(item))
        sys.exit(0)
    polls = int((STATE / "polls").read_text())
    (STATE / "polls").write_text(str(polls + 1))
    phases = scenario["phases"]
    print(json.dumps(execution(args[4], phases[min(polls, len(phases) - 1)])))
elif args[:4] == ["run", "jobs", "executions", "list"]:
    delay_any("executions-list")
    fail("executions-list")
    if scenario.get("rawList") is not None:
        print(scenario["rawList"])
    else:
        file = STATE / "executions.json"
        chosen = scenario.get("listOverride")
        entries = chosen if chosen is not None else (json.loads(file.read_text()) if file.exists() else [])
        print(json.dumps(entries))
elif args[:4] == ["run", "jobs", "executions", "cancel"]:
    delay_any("cancel")
    fail("cancel")
    registry = STATE / "executions.json"
    listed = json.loads(registry.read_text()) if registry.exists() else []
    if not (STATE / "polls").exists() and not any(
            i.get("metadata", {{}}).get("name") == args[4] for i in listed):
        sys.stderr.write("ERROR: (gcloud.run.jobs.executions.cancel) Execution [%s] could not be found.\n" % args[4])
        sys.exit(1)
    for item in listed:
        if item.get("metadata", {{}}).get("name") == args[4]:
            ended = scenario.get("cancelFinds")
            item["status"] = execution(args[4], ended or "cancelled")["status"]
            if ended:
                registry.write_text(json.dumps(listed))
                sys.stderr.write("ERROR: (gcloud.run.jobs.executions.cancel) [%s] has completed "
                                 "successfully before it could be cancelled.\n" % args[4])
                sys.exit(1)
    registry.write_text(json.dumps(listed))
elif args[:2] == ["storage", "cp"]:
    source, destination = args[2], args[3]
    if destination.startswith("gs://"):
        name = object_name(destination)
        kind = role(name)
        create_only = "--if-generation-match=0" in args[4:]
        delay_any("upload", kind)
        fail_any("upload", kind, kind + "-create")
        target = bucket_path(destination)
        if create_only and target.exists():
            sys.stderr.write("ERROR: HTTPError 412: conditionNotMet\n")
            sys.exit(1)
        target.parent.mkdir(parents=True, exist_ok=True)
        if source == "-":
            target.write_text(standard_input, encoding="utf-8")
        else:
            shutil.copyfile(source, target)
        lost = scenario.get("lostCreate") or []
        if create_only and (lost is True or kind in lost or name in lost):
            sys.stderr.write("ERROR: connection reset while uploading\n")
            sys.exit(1)
    else:
        name = object_name(source)
        kind = role(name)
        delay_any("download", kind)
        fail_any("download", kind, kind + "-download")
        src = bucket_path(source)
        if not src.exists():
            sys.stderr.write("ERROR: The following URLs matched no objects or files:\n" + source + "\n")
            sys.exit(1)
        partial = scenario.get("downloadPartialBytes")
        if partial is not None:
            pathlib.Path(destination).write_bytes(src.read_bytes()[:int(partial)])
            sys.stderr.write("ERROR: download interrupted\n")
            sys.exit(1)
        data = src.read_bytes()
        if scenario.get("downloadCorrupt"):
            data = bytes((b + 1) % 256 for b in data)
            # Like gcloud, a failed hash check removes the file before the command fails.
            if os.environ.get("CLOUDSDK_STORAGE_CHECK_HASHES") != "never":
                sys.stderr.write("ERROR: hashes do not match\n")
                sys.exit(1)
        pathlib.Path(destination).write_bytes(data)
elif args[:2] == ["storage", "cat"]:
    name = object_name(args[2])
    kind = role(name)
    delay_any("cat", "cat-" + kind)
    fail_any("cat", "cat-" + kind)
    path = bucket_path(args[2])
    if not path.exists():
        sys.stderr.write("ERROR: The following URLs matched no objects or files:\n" + args[2] + "\n")
        sys.exit(1)
    sys.stdout.buffer.write(path.read_bytes())
    sys.stdout.buffer.flush()
elif args[:2] == ["storage", "rm"]:
    name = object_name(args[2])
    kind = role(name)
    delay_any("delete", "delete-" + kind)
    fail_any("delete", "delete-" + kind)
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
            "modelHashes": dict(MODEL_HASHES), "fail": {}, "document": {}, "delay": {},
            "lostCreate": [], "downloadPartialBytes": None, "downloadCorrupt": False,
            "describeReply": None, "prewriteResult": False,
        }
        self.configure(**scenario)

    def configure(self, **changes) -> None:
        self.scenario.update(changes)
        (self.state / "scenario.json").write_text(json.dumps(self.scenario))

    def calls(self) -> list[list[str]]:
        log = self.state / "calls.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def inputs(self) -> list[str]:
        """Each recorded call's standard input, line for line with ``calls()``."""
        log = self.state / "inputs.jsonl"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def commands(self) -> list[str]:
        """The first words of every call, e.g. ``storage cp`` or ``run jobs execute``."""
        return [" ".join(call[: 4 if call[:3] == ["run", "jobs", "executions"] else 3 if call[0] == "run" else 2])
                for call in self.calls()]

    def objects(self) -> list[str]:
        root = self.state / "bucket"
        return sorted(str(path.relative_to(root)) for path in root.rglob("*") if path.is_file())

    def put(self, relative: str, data: str | bytes) -> Path:
        path = self.state / "bucket" / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data.encode("utf-8") if isinstance(data, str) else data)
        return path

    def get(self, relative: str) -> bytes:
        return (self.state / "bucket" / relative).read_bytes()

    def set_executions(self, items: list[dict]) -> None:
        (self.state / "executions.json").write_text(json.dumps(items))


class FakeBucketTransport:
    """A Server job transport backed by a FakeGcloud bucket that refuses late writes."""

    def __init__(self, fake: FakeGcloud) -> None:
        self.fake, self.events = fake, []

    def _path(self, name: str) -> Path:
        return self.fake.state / "bucket" / name

    def stat(self, bucket: str, name: str):
        from Server.transcribe_job import TransportError
        self.events.append(("stat", name))
        path = self._path(name)
        if not path.exists():
            raise TransportError("http_404")
        return path.stat().st_size, "1"

    def read_range(self, bucket: str, name: str, generation: str, start: int, length: int) -> bytes:
        self.events.append(("read_range", name))
        return self._path(name).read_bytes()[start:start + length]

    def stream_read(self, bucket: str, name: str, generation: str, length: int, sink) -> None:
        raise AssertionError("a discarded late execution must not read audio")

    def write(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        raise AssertionError("a discarded late execution must not write")

    def create(self, bucket: str, name: str, data: bytes, content_type: str) -> None:
        from Server.transcribe_job import ObjectExists
        self.events.append(("create", name))
        if self._path(name).exists():
            raise ObjectExists("object_exists")
        raise AssertionError("a discarded late execution must not create")

    def delete(self, bucket: str, name: str) -> bool:
        raise AssertionError("a discarded late execution must not delete")
