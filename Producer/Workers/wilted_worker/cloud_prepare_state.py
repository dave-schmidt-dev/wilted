"""Pure state, validation and bucket-shape helpers for the cloud prepare worker."""
from __future__ import annotations

import json
import math
import os
import re
from pathlib import Path

from .cloud_find_execution import _REQUEST_ID
from .cloud_transcript import (
    CALL_TIMEOUT_S,
    CANCEL_TIMEOUT_S,
    _DIGEST,
    _NAME,
    MAX_RESULT_BYTES,
    CloudConfig,
    _Gcloud,
    _execution_state,
    _fail,
    _parse_time,
    _require_storable,
    _segments_from_rows,
)
from .constants import CLOUD_MODEL_HASHES, PROTOCOL_VERSION
from .reporting import WorkerError

_SHA256 = re.compile(r"[0-9a-f]{64}\Z")
# What gcloud prints for an object, or an execution, that does not exist. A sign-in or
# timeout error can hold the words "not found" too, so only a plain failure counts.
_NO_OBJECT = re.compile(r"matched no objects", re.IGNORECASE)
_NO_EXECUTION = re.compile(r"could not be found|cannot find execution", re.IGNORECASE)
_FAILURE_CODE = re.compile(r"[a-z][a-z0-9_-]{0,63}\Z")
_MESSAGES = {
    "invalid-request": "The request is not valid.",
    "cloud-too-long": "The audio is longer than the cloud limit.",
    "cloud-image-changed": "The deployed job image is not the admitted digest.",
    "cloud-auth": "gcloud is not signed in or not allowed.",
    "cloud-job-failed": "The cloud operation failed.",
    "cloud-timeout": "The cloud operation timed out.",
    "cloud-result-invalid": "The cloud result is not valid.",
    "cloud-download-invalid": "The downloaded audio did not match the cloud result.",
    "cloud-store-unavailable": "The cloud transcript could not be stored.",
    "discard-unfinished": "The request could not be discarded yet.",
}


def _message(code: str) -> str:
    return _MESSAGES.get(code, "The cloud operation failed.")


def code_of(error: WorkerError) -> str:
    return error.code if error.code in _MESSAGES else "cloud-job-failed"


def code_from(code: str | None) -> str:
    return code if code in _MESSAGES else "cloud-job-failed"


def says_missing(error: WorkerError, pattern: re.Pattern) -> bool:
    return error.code == "cloud-job-failed" and bool(pattern.search(str(error)))


def failure(operation: str, code: str, *, submitted: bool | None = None,
            bytes_transferred: int | None = None) -> dict:
    answer: dict = {"ok": False, "operation": operation, "protocolVersion": PROTOCOL_VERSION,
                    "code": code, "message": _message(code)}
    if submitted is not None:
        answer["submitted"] = submitted
    if bytes_transferred is not None:
        answer["bytesTransferred"] = bytes_transferred
    return answer


def operation_failure(operation: str, code: str) -> dict:
    """The fixed failure for an operation's unexpected error, with its required extra key."""
    if operation == "cloud-start":
        return failure(operation, code, submitted=False)
    if operation == "cloud-collect":
        return failure(operation, code, bytes_transferred=0)
    return failure(operation, code)


def request_id(request: dict) -> str:
    value = request.get("requestID")
    if not isinstance(value, str) or not _REQUEST_ID.match(value):
        raise _fail("invalid-request", "requestID is invalid")
    return value


def request_ids(request: dict) -> list[str]:
    values = request.get("requestIDs")
    if not isinstance(values, list) or not 1 <= len(values) <= 50:
        raise _fail("invalid-request", "requestIDs must hold 1 to 50 ids")
    seen, ordered = set(), []
    for value in values:
        if not isinstance(value, str) or not _REQUEST_ID.match(value):
            raise _fail("invalid-request", "requestIDs holds an invalid id")
        if value not in seen:
            seen.add(value)
            ordered.append(value)
    return ordered


def prepare_request_document(request: dict) -> tuple[str, float]:
    """Validate only the request shape; the job checks the document's contents."""
    raw = request.get("prepareRequest")
    keys = {"schema", "enclosureAddress", "audioSeconds", "tokenBudget", "options"}
    if type(raw) is not dict or set(raw) != keys:
        raise _fail("invalid-request", "prepareRequest is invalid")
    if type(raw["schema"]) is not int or raw["schema"] != 1:
        raise _fail("invalid-request", "prepareRequest.schema is invalid")
    if not isinstance(raw["enclosureAddress"], str):
        raise _fail("invalid-request", "prepareRequest.enclosureAddress is invalid")
    seconds = raw["audioSeconds"]
    if type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds <= 0:
        raise _fail("invalid-request", "prepareRequest.audioSeconds is invalid")
    if type(raw["tokenBudget"]) is not int:
        raise _fail("invalid-request", "prepareRequest.tokenBudget is invalid")
    if type(raw["options"]) is not dict:
        raise _fail("invalid-request", "prepareRequest.options is invalid")
    document = {"schema": 1, "enclosureAddress": raw["enclosureAddress"],
                "audioSeconds": seconds, "tokenBudget": raw["tokenBudget"],
                "options": raw["options"]}
    try:
        text = json.dumps(document, sort_keys=True, separators=(",", ":"),
                          ensure_ascii=False, allow_nan=False)
    except (TypeError, ValueError):
        raise _fail("invalid-request", "prepareRequest is not JSON") from None
    return text, float(seconds)


def result_path(request: dict) -> Path:
    raw = request.get("resultPath")
    if not isinstance(raw, str) or not os.path.isabs(raw):
        raise _fail("invalid-request", "resultPath must be absolute")
    path = Path(raw)
    if not path.parent.is_dir():
        raise _fail("invalid-request", "resultPath folder does not exist")
    return path


def collect_target(request: dict) -> tuple[str, Path]:
    recorded = request.get("imageDigest")
    if not isinstance(recorded, str) or not _DIGEST.match(recorded):
        raise _fail("invalid-request", "imageDigest is invalid")
    raw = request.get("outputPath")
    if not isinstance(raw, str) or not os.path.isabs(raw):
        raise _fail("invalid-request", "outputPath must be absolute")
    output_path = Path(raw)
    if os.path.lexists(output_path) or not output_path.parent.is_dir():
        raise _fail("invalid-request", "outputPath must not exist in an existing folder")
    return recorded, output_path


def start_view(request_id_value: str, config: CloudConfig, timeout_s: int, state: str,
               execution_name: str | None = None, repeated: bool = False) -> dict:
    return {"ok": True, "operation": "cloud-start", "protocolVersion": PROTOCOL_VERSION,
            "requestID": request_id_value, "state": state, "executionName": execution_name,
            "repeated": repeated, "imageDigest": config.image_digest,
            "taskTimeoutSeconds": timeout_s}


def run_view(state: str, rows: list[dict], *, stage: str | None = None,
             failure: str | None = None, claimed_execution: str | None = None,
             discarded: bool = False, fields: dict | None = None) -> dict:
    fields = fields or {}
    return {"state": state, "stage": stage, "failure": failure,
            "claimedExecution": claimed_execution, "discarded": discarded,
            "executions": rows, "usage": fields.get("usage"),
            "unansweredRequests": fields.get("unansweredRequests"),
            "outputByteCount": fields.get("outputByteCount"),
            "audioSeconds": fields.get("audioSeconds")}


class BucketAccess:
    """The few ``gcloud storage`` shapes one request's objects allow."""

    def __init__(self, gcloud: _Gcloud, config: CloudConfig) -> None:
        self.gcloud, self.config = gcloud, config

    def uri(self, name: str) -> str:
        return f"gs://{self.config.bucket}/{name}"

    def cat(self, name: str, timeout: float, stage: str) -> tuple[str | None, str | None]:
        """Read one small object; return its text or ``missing`` or the gcloud error code."""
        try:
            return self.gcloud.run(["storage", "cat", self.uri(name)], timeout=timeout,
                                   stage=stage, failure="cloud-job-failed"), None
        except WorkerError as error:
            return None, "missing" if says_missing(error, _NO_OBJECT) else error.code

    def create_only(self, name: str, content: str, content_type: str,
                    timeout_for, stage: str) -> tuple[bool, str | None]:
        """Create only when absent; decide from the stored bytes after any failure."""
        try:
            self.gcloud.run(["storage", "cp", "-", self.uri(name), "--if-generation-match=0",
                             f"--content-type={content_type}", "--quiet"],
                            input_text=content, timeout=timeout_for(), stage=stage,
                            failure="cloud-job-failed")
            return True, None
        except WorkerError:
            pass
        try:
            text, error = self.cat(name, timeout_for(), stage)
        except WorkerError as error:
            return False, error.code
        if error is not None:
            return False, error
        return text == content or text.strip() == content.strip(), "cloud-job-failed"

    def read_claim(self, request_id_value: str, timeout: float) -> tuple[str | None, str | None]:
        """Read ``prep/<id>/claim``: a name, ``discarded``, or missing/unreadable."""
        text, error = self.cat(f"prep/{request_id_value}/claim", timeout, "cloud.read")
        if error is not None:
            return None, error
        content = text.strip()
        if content == "discarded":
            return "discarded", None
        if _NAME.match(content):
            return content, None
        return None, "unreadable"

    def delete(self, name: str, timeout: float, stage: str) -> bool:
        try:
            self.gcloud.run(["storage", "rm", self.uri(name), "--quiet"], timeout=timeout,
                            stage=stage, failure="cloud-job-failed")
            return True
        except WorkerError as error:
            return says_missing(error, _NO_OBJECT)

    def cancel_execution(self, name: str) -> tuple[bool, dict | None]:
        """Cancel one execution; return whether it is over, and its last row when readable.

        ``gcloud`` also fails when the execution ended first or no longer exists, so the
        execution itself decides, not the cancel command's reply.
        """
        place = [name, "--region", self.config.region]
        cancelled = True
        try:
            self.gcloud.run(["run", "jobs", "executions", "cancel", *place, "--quiet"],
                            timeout=CANCEL_TIMEOUT_S, stage="cloud.discard", failure="cloud-job-failed")
        except WorkerError as error:
            if says_missing(error, _NO_EXECUTION):
                return True, None
            cancelled = False
        try:
            row = execution_row(json.loads(self.gcloud.run(
                ["run", "jobs", "executions", "describe", *place, "--format=json"],
                timeout=CALL_TIMEOUT_S, stage="cloud.discard", failure="cloud-job-failed")))
        except WorkerError as error:
            return cancelled or says_missing(error, _NO_EXECUTION), None
        except ValueError:
            return cancelled, None
        return cancelled or row["state"] != "running", row


def execution_row(item: object) -> dict:
    """One execution list row with epoch-second times and its ended or running state."""
    metadata = item.get("metadata") if isinstance(item, dict) else None
    name = metadata.get("name") if isinstance(metadata, dict) else None
    if not isinstance(name, str) or not _NAME.match(name):
        raise ValueError("invalid execution name")
    try:
        parsed = _execution_state(json.dumps(item), name, require_seconds=False)
    except (WorkerError, ValueError, TypeError) as error:
        raise ValueError("invalid execution") from error
    status = item.get("status")
    created = _parse_time(metadata.get("creationTimestamp"))
    started = _parse_time(status.get("startTime")) if isinstance(status, dict) else None
    completed = _parse_time(status.get("completionTime")) if isinstance(status, dict) else None
    state = parsed["state"]
    if state == "failed" and _was_cancelled(status):
        state = "cancelled"
    return {"name": name, "createdAt": created, "startedAt": started,
            "completedAt": completed, "state": state}


def _was_cancelled(status: object) -> bool:
    """Distinguish a cancelled execution from a failed one after ``_execution_state``."""
    if not isinstance(status, dict):
        return False
    conditions = status.get("conditions")
    if not isinstance(conditions, list):
        return False
    completed = next((c for c in conditions
                      if isinstance(c, dict) and c.get("type") == "Completed"), None)
    if not isinstance(completed, dict):
        return False
    flag = completed.get("status")
    if flag == "True":
        cancelled = status.get("cancelledCount", 0)
        succeeded = status.get("succeededCount", 0)
        return type(cancelled) is int and cancelled > 0 and not (type(succeeded) is int and succeeded > 0)
    if flag == "False":
        words = f"{completed.get('reason', '')} {completed.get('message', '')}".casefold()
        return "cancel" in words
    return False


def _result_fields(document: dict) -> dict:
    usage = document.get("usage")
    if not isinstance(usage, list):
        usage = None
    unanswered = document.get("unansweredRequests")
    if type(unanswered) is not int or unanswered < 0:
        unanswered = None
    seconds = document.get("audioSeconds")
    if type(seconds) not in (int, float) or not math.isfinite(seconds):
        seconds = None
    output = document.get("output")
    byte_count = output.get("byteCount") if isinstance(output, dict) else None
    if type(byte_count) is not int or byte_count < 0:
        byte_count = None
    return {"usage": usage, "unansweredRequests": unanswered,
            "outputByteCount": byte_count, "audioSeconds": seconds}


def result_summary(text: str, request_id_value: str) -> dict:
    """Classify one ``result.json`` for ``cloud-check``; raises ``ValueError`` when malformed."""
    if len(text.encode("utf-8")) > MAX_RESULT_BYTES:
        raise ValueError("result too large")
    try:
        document = json.loads(text)
    except ValueError:
        raise ValueError("invalid result") from None
    if not isinstance(document, dict):
        raise ValueError("invalid result")
    if type(document.get("schema")) is not int or document.get("schema") != 1:
        raise ValueError("invalid result schema")
    ok = document.get("ok")
    if ok is True:
        if document.get("requestID") != request_id_value:
            raise ValueError("other request")
        state, failure_code = "finished", None
    elif ok is False:
        # The job's failure document carries no request ID, because it is already stored
        # under this request's own result object.
        if "requestID" in document and document["requestID"] != request_id_value:
            raise ValueError("other request")
        failure_code = document.get("failure")
        if not isinstance(failure_code, str) or not _FAILURE_CODE.match(failure_code):
            raise ValueError("invalid failure")
        state = "failed"
    else:
        raise ValueError("invalid result status")
    return {"state": state, "failure": failure_code, **_result_fields(document)}


def collect_result(text: str, request_id_value: str, image_digest: str) -> dict:
    """Validate the result a finished prepare job stored before downloading its audio."""
    bad = lambda: _fail("cloud-result-invalid", "the cloud result is not valid")  # noqa: E731
    if len(text.encode("utf-8")) > MAX_RESULT_BYTES:
        raise bad()
    try:
        document = json.loads(text)
    except ValueError:
        raise bad() from None
    if not isinstance(document, dict):
        raise bad()
    if type(document.get("schema")) is not int or document.get("schema") != 1:
        raise bad()
    ok = document.get("ok")
    if ok is False:
        raise _fail("cloud-job-failed", "the cloud job failed")
    if ok is not True:
        raise bad()
    if document.get("requestID") != request_id_value:
        raise bad()
    if document.get("imageDigest") != image_digest:
        raise _fail("cloud-image-changed", "the cloud result names another image")
    if document.get("modelHashes") != CLOUD_MODEL_HASHES:
        raise bad()
    source_sha = document.get("sourceSHA256")
    if not isinstance(source_sha, str) or not _SHA256.match(source_sha):
        raise bad()
    seconds = document.get("audioSeconds")
    if type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds <= 0:
        raise bad()
    rows = document.get("cues")
    if not isinstance(rows, list):
        raise bad()
    converted = []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("text"), str):
            raise bad()
        converted.append({"text": row["text"].strip(),
                          "start_s": row.get("start"), "end_s": row.get("end")})
    try:
        segments = _segments_from_rows(converted)
    except (ValueError, KeyError, TypeError):
        raise bad() from None
    try:
        _require_storable(segments, float(seconds))
    except WorkerError as error:
        if error.code == "cloud-result-invalid":
            raise
        raise bad() from None
    output = document.get("output")
    if not isinstance(output, dict):
        raise bad()
    sha, count, changed = output.get("sha256"), output.get("byteCount"), output.get("changed")
    if not isinstance(sha, str) or not _SHA256.match(sha):
        raise bad()
    if type(count) is not int or count <= 0:
        raise bad()
    if type(changed) is not bool:
        raise bad()
    return {"document": document, "segments": segments, "sourceSHA256": source_sha,
            "audioSeconds": float(seconds),
            "output": {"sha256": sha, "byteCount": count, "changed": changed}}


def status_stage(text: str) -> str | None:
    """The stage name a running job last wrote, or ``None`` when unreadable."""
    try:
        document = json.loads(text)
    except ValueError:
        return None
    if not isinstance(document, dict):
        return None
    stage = document.get("stage")
    return stage if isinstance(stage, str) else None
