"""Start, check, collect and discard one Cloud prepare job request.

The app owns the spending ledger and reservations. These operations only
answer what happened and move one request's objects; none of them cancels an
execution except ``cloud-discard``, and none routes through ``_wait``.
"""
from __future__ import annotations

import contextlib
import hashlib
import json
import math
import os
import shutil
import stat
import tempfile
import time
from pathlib import Path

from . import reporting as _worker_reporting
from .cloud_find_execution import list_execution_items, match_executions
from .cloud_prepare_state import (
    BucketAccess,
    code_from,
    code_of,
    collect_result,
    collect_target,
    execution_row,
    failure,
    operation_failure,
    prepare_request_document,
    request_id,
    request_ids,
    result_path,
    result_summary,
    run_view,
    start_view,
    status_stage,
)
from .cloud_transcript import (
    CALL_TIMEOUT_S,
    CLOUD_MAX_AUDIO_SECONDS,
    TRANSFER_TIMEOUT_S,
    CloudConfig,
    TranscriptStore,
    _Gcloud,
    _NAME,
    _fail,
    deployed_digest,
)
from .constants import (
    CLOUD_PREPARE_AI_RETRY_TIMEOUT_S,
    CLOUD_PREPARE_DOWNLOAD_TIMEOUT_S,
    CLOUD_PREPARE_RENDER_AUDIO_DIVISOR,
    CLOUD_PREPARE_RENDER_BASE_S,
    CLOUD_PREPARE_TRANSCRIPTION_AUDIO_DIVISOR,
    CLOUD_PREPARE_TRANSCRIPTION_BASE_S,
    CLOUD_PREPARE_TRANSCRIPTION_FLOOR_S,
    PROTOCOL_VERSION,
)
from .reporting import WorkerError

START_DEADLINE_S, CHECK_DEADLINE_S = 90.0, 120.0
_now = time.monotonic


def cloud_prepare_task_timeout_seconds(audio_seconds: float) -> int:
    """The run limit and reserved compute time for this audio."""
    transcription = max(CLOUD_PREPARE_TRANSCRIPTION_FLOOR_S,
                        audio_seconds / CLOUD_PREPARE_TRANSCRIPTION_AUDIO_DIVISOR
                        + CLOUD_PREPARE_TRANSCRIPTION_BASE_S)
    total = (transcription + CLOUD_PREPARE_DOWNLOAD_TIMEOUT_S
             + CLOUD_PREPARE_AI_RETRY_TIMEOUT_S
             + audio_seconds / CLOUD_PREPARE_RENDER_AUDIO_DIVISOR + CLOUD_PREPARE_RENDER_BASE_S)
    return int(math.ceil(total))


def _remaining(deadline: float) -> float:
    left = deadline - _now()
    if left <= 0:
        raise _fail("cloud-timeout", "the cloud operation deadline ended")
    return left


def _write_result_file(path: Path, answer: dict) -> None:
    """Write the answer once, synced and renamed with owner-only permissions."""
    try:
        data = json.dumps(answer, sort_keys=True, separators=(",", ":"),
                          ensure_ascii=False).encode("utf-8")
        descriptor, name = tempfile.mkstemp(prefix=".cloud-start-", dir=path.parent)
        temporary = Path(name)
        try:
            with os.fdopen(descriptor, "wb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
            os.chmod(temporary, 0o600)
            os.replace(temporary, path)
            os.chmod(path, 0o600)
            temporary = None
        finally:
            if temporary is not None:
                with contextlib.suppress(OSError):
                    temporary.unlink()
        with contextlib.suppress(OSError):
            directory = os.open(path.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
    except OSError:
        pass


class _StartAttempt:
    """Whether a paid run may exist, so no fault can answer "not submitted" while one might."""

    def __init__(self, uncertain: bool) -> None:
        self.may_exist = uncertain


def _report_submission(stage: str, detail: str, **fields) -> None:
    """Report progress about a submitted run; a closed progress pipe must not hide the run."""
    with contextlib.suppress(OSError, ValueError):
        _worker_reporting.progress(stage, detail, **fields)


def _start_cloud(bucket: BucketAccess, config: CloudConfig, request_id_value: str,
                 request_text: str, timeout_s: int, uncertain: bool, attempt: _StartAttempt) -> dict:
    gcloud = bucket.gcloud
    deadline = _now() + START_DEADLINE_S
    if uncertain:
        try:
            items, _reason = list_execution_items(gcloud, timeout=_remaining(deadline))
        except WorkerError:
            items = None
        if items is None:
            return start_view(request_id_value, config, timeout_s, "start-unknown")
        try:
            claim, claim_error = bucket.read_claim(request_id_value, _remaining(deadline))
        except WorkerError:
            return start_view(request_id_value, config, timeout_s, "start-unknown")
        if claim_error is not None:
            if claim_error != "missing":
                return start_view(request_id_value, config, timeout_s, "start-unknown")
        elif claim == "discarded":
            return start_view(request_id_value, config, timeout_s, "discarded")
        elif claim:
            return start_view(request_id_value, config, timeout_s, "started", claim, True)
        matches, unreadable = match_executions(items, request_id_value)
        if matches:
            name = matches[0]["metadata"]["name"]
            return start_view(request_id_value, config, timeout_s, "started", name, True)
        if unreadable:
            return start_view(request_id_value, config, timeout_s, "start-unknown")
        attempt.may_exist = False
    try:
        digest = deployed_digest(gcloud, timeout=_remaining(deadline))
        if digest != config.image_digest:
            raise _fail("cloud-image-changed", "the deployed image is not the admitted one")
    except WorkerError as error:
        return failure("cloud-start", code_of(error), submitted=False)
    try:
        uploaded, error_code = bucket.create_only(
            f"req/{request_id_value}.json", request_text, "application/json",
            lambda: _remaining(deadline), "cloud.upload")
    except WorkerError as error:
        uploaded, error_code = False, error.code
    if not uploaded:
        return failure("cloud-start", code_from(error_code), submitted=False)
    try:
        left = _remaining(deadline)
    except WorkerError as error:
        return failure("cloud-start", code_of(error), submitted=False)
    _worker_reporting.progress(
        "cloud.run", json.dumps({"job": config.job, "imageDigest": config.image_digest}, sort_keys=True),
        0.0, request_id=request_id_value)
    attempt.may_exist = True
    try:
        reply = gcloud.run(
            ["run", "jobs", "execute", config.job, "--region", config.region, "--async",
             f"--args=prepare,{request_id_value}",
             f"--update-env-vars=WILTED_REQUEST_ID={request_id_value}",
             f"--task-timeout={timeout_s}s", "--format=json"],
            timeout=left, stage="cloud.run", failure="cloud-job-failed")
    except Exception:  # noqa: BLE001 - past this point the job may exist, so never answer "not submitted"
        _report_submission("cloud.submit-unconfirmed",
                           f"job {config.job} may have been submitted",
                           request_id=request_id_value)
        return start_view(request_id_value, config, timeout_s, "start-unknown")
    except BaseException:
        _report_submission("cloud.submit-unconfirmed",
                           f"job {config.job} may have been submitted",
                           request_id=request_id_value)
        raise
    try:
        document = json.loads(reply)
        metadata = document.get("metadata") if isinstance(document, dict) else None
        candidate = metadata.get("name") if isinstance(metadata, dict) else None
    except ValueError:
        candidate = None
    if not isinstance(candidate, str) or not _NAME.match(candidate):
        _report_submission("cloud.submit-unconfirmed",
                           f"job {config.job} may have been submitted",
                           request_id=request_id_value)
        return start_view(request_id_value, config, timeout_s, "start-unknown")
    _report_submission("cloud.submitted", f"job {config.job} submitted",
                       execution_name=candidate, request_id=request_id_value)
    return start_view(request_id_value, config, timeout_s, "started", candidate)


def _start_operation(request: dict) -> dict:
    target = None
    try:
        request_id_value = request_id(request)
        target = result_path(request)
        config = CloudConfig.from_request(request)
        request_text, audio_seconds = prepare_request_document(request)
        uncertain = request.get("uncertain", False)
        if type(uncertain) is not bool:
            raise _fail("invalid-request", "uncertain must be a boolean")
        timeout_s = cloud_prepare_task_timeout_seconds(audio_seconds)
    except WorkerError as error:
        answer = failure("cloud-start", code_of(error), submitted=False)
        if target is not None:
            _write_result_file(target, answer)
        return answer
    if audio_seconds > CLOUD_MAX_AUDIO_SECONDS:
        answer = failure("cloud-start", "cloud-too-long", submitted=False)
    else:
        attempt = _StartAttempt(uncertain)
        try:
            bucket = BucketAccess(_Gcloud(config), config)
            answer = _start_cloud(bucket, config, request_id_value, request_text, timeout_s,
                                  uncertain, attempt)
        except Exception:  # noqa: BLE001 - fixed answer, never leak paths or addresses
            answer = (start_view(request_id_value, config, timeout_s, "start-unknown")
                      if attempt.may_exist
                      else failure("cloud-start", "cloud-job-failed", submitted=False))
    _write_result_file(target, answer)
    return answer


def _running_view(bucket: BucketAccess, request_id_value: str, rows: list[dict],
                  claimed: str | None, deadline: float) -> dict:
    stage = None
    try:
        text, error = bucket.cat(f"prep/{request_id_value}/status.json",
                                 _remaining(deadline), "cloud.check")
        if error is None:
            stage = status_stage(text)
    except WorkerError:
        pass
    return run_view("running", rows, stage=stage, claimed_execution=claimed)


def _check_one(bucket: BucketAccess, request_id_value: str, items: list,
               deadline: float) -> dict:
    matches, unreadable = match_executions(items, request_id_value)
    rows, rows_ok = [], True
    for item in matches:
        try:
            rows.append(execution_row(item))
        except ValueError:
            rows_ok = False
    if not rows_ok:
        return run_view("unknown", [])
    try:
        text, error = bucket.cat(f"prep/{request_id_value}/result.json",
                                 _remaining(deadline), "cloud.check")
    except WorkerError:
        return run_view("unknown", rows)
    if error is not None:
        if error == "cloud-result-invalid":
            return run_view("failed", rows, failure=error)
        if error != "missing":
            return run_view("unknown", rows)
    else:
        try:
            summary = result_summary(text, request_id_value)
        except ValueError:
            return run_view("failed", rows, failure="cloud-result-invalid")
        fields = {key: summary[key]
                  for key in ("usage", "unansweredRequests", "outputByteCount", "audioSeconds")}
        return run_view(summary["state"], rows, failure=summary["failure"], fields=fields)
    try:
        claim, claim_error = bucket.read_claim(request_id_value, _remaining(deadline))
    except WorkerError:
        return run_view("unknown", rows)
    if claim_error is not None:
        if claim_error != "missing":
            return run_view("unknown", rows)
        claim = None
    if claim == "discarded":
        return run_view("gone", rows, discarded=True)
    claimed = claim
    if claimed is not None:
        row = next((item for item in rows if item["name"] == claimed), None)
        if row is None:
            return run_view("unknown", rows, claimed_execution=claimed)
        if row["state"] == "running":
            return _running_view(bucket, request_id_value, rows, claimed, deadline)
        if row["state"] == "succeeded":
            return run_view("gone", rows, claimed_execution=claimed)
        failure_code = "run-timeout" if row["state"] == "timeout" else "run-died"
        return run_view("failed", rows, failure=failure_code, claimed_execution=claimed)
    if any(item["state"] == "running" for item in rows):
        return _running_view(bucket, request_id_value, rows, None, deadline)
    if unreadable:
        # An entry nobody can read may be a run for this request that is still going.
        return run_view("unknown", rows)
    if any(item["state"] == "succeeded" for item in rows):
        return run_view("gone", rows)
    if rows:
        failure_code = "run-timeout" if any(item["state"] == "timeout" for item in rows) else "run-died"
        return run_view("failed", rows, failure=failure_code)
    return run_view("not-started", rows)


def _check_operation(request: dict) -> dict:
    try:
        config = CloudConfig.from_request(request)
        ids = request_ids(request)
    except WorkerError as error:
        return failure("cloud-check", code_of(error))
    deadline = _now() + CHECK_DEADLINE_S
    bucket = BucketAccess(_Gcloud(config), config)
    try:
        items, _reason = list_execution_items(bucket.gcloud, timeout=_remaining(deadline))
    except WorkerError:
        items = None
    if items is None:
        runs = {value: run_view("unknown", []) for value in ids}
    else:
        runs = {value: _check_one(bucket, value, items, deadline) for value in ids}
    return {"ok": True, "operation": "cloud-check", "protocolVersion": PROTOCOL_VERSION,
            "runs": runs}


def _folder_bytes(directory: Path) -> int:
    total = 0
    for root, _dirs, names in os.walk(directory):
        for name in names:
            try:
                info = os.stat(os.path.join(root, name), follow_symlinks=False)
            except OSError:
                continue
            if stat.S_ISREG(info.st_mode):
                total += info.st_size
    return total


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1 << 20):
            digest.update(chunk)
    return digest.hexdigest()


def _collect_operation(request: dict) -> dict:
    try:
        request_id_value = request_id(request)
        config = CloudConfig.from_request(request)
        recorded, output_path = collect_target(request)
    except WorkerError as error:
        return failure("cloud-collect", code_of(error), bytes_transferred=0)
    bucket = BucketAccess(_Gcloud(config), config)
    try:
        text, error = bucket.cat(f"prep/{request_id_value}/result.json", CALL_TIMEOUT_S, "cloud.collect")
    except WorkerError as error:
        text, error = None, error.code
    if error is not None:
        code = error if error in ("cloud-auth", "cloud-result-invalid") else "cloud-job-failed"
        return failure("cloud-collect", code, bytes_transferred=0)
    try:
        validated = collect_result(text, request_id_value, recorded)
    except WorkerError as error:
        return failure("cloud-collect", code_of(error), bytes_transferred=0)
    try:
        temporary = Path(tempfile.mkdtemp(prefix=".cloud-collect-", dir=output_path.parent))
    except OSError:
        return failure("cloud-collect", "cloud-download-invalid", bytes_transferred=0)
    bytes_transferred = 0
    try:
        destination = temporary / "ready.mp3"
        copy_error = None
        # One plain stream without gcloud's own hash check: a sliced download leaves a file
        # with holes, and a failed hash check deletes it, so neither shows the bytes that were
        # paid for. The size and SHA-256 are checked below.
        downloader = _Gcloud(config)
        downloader.env = {**downloader.env, "CLOUDSDK_STORAGE_CHECK_HASHES": "never",
                          "CLOUDSDK_STORAGE_SLICED_OBJECT_DOWNLOAD_THRESHOLD": "0"}
        try:
            downloader.run(
                ["storage", "cp", bucket.uri(f"prep/{request_id_value}/ready.mp3"),
                 str(destination), "--quiet"],
                timeout=TRANSFER_TIMEOUT_S, stage="cloud.collect", failure="cloud-job-failed")
        except Exception as error:  # noqa: BLE001 - the bytes that arrived are still counted
            copy_error = error
        bytes_transferred = _folder_bytes(temporary)
        if copy_error is not None:
            code = ("cloud-auth" if getattr(copy_error, "code", None) == "cloud-auth"
                    else "cloud-job-failed")
            return failure("cloud-collect", code, bytes_transferred=bytes_transferred)
        output = validated["output"]
        try:
            info = os.stat(destination, follow_symlinks=False)
            matches = (stat.S_ISREG(info.st_mode) and info.st_size == output["byteCount"]
                       and _sha256_file(destination) == output["sha256"])
        except OSError:
            matches = False
        if not matches:
            return failure("cloud-collect", "cloud-download-invalid",
                           bytes_transferred=bytes_transferred)
        # The audio moves last, so a stop at any point leaves no output file behind.
        try:
            TranscriptStore(config.store_directory).save(
                validated["sourceSHA256"], recorded, validated["segments"],
                {"requestID": request_id_value, "imageDigest": recorded, "collected": True})
        except Exception:  # noqa: BLE001 - any failed save ends the same way
            return failure("cloud-collect", "cloud-store-unavailable",
                           bytes_transferred=bytes_transferred)
        try:
            os.chmod(destination, 0o600)
            os.replace(destination, output_path)
        except OSError:
            return failure("cloud-collect", "cloud-download-invalid",
                           bytes_transferred=bytes_transferred)
        document = validated["document"]
        worker = document.get("worker")
        if not isinstance(worker, dict):
            worker = {}
            document["worker"] = worker
        worker["audioPath"] = str(output_path)
        return {"ok": True, "operation": "cloud-collect", "protocolVersion": PROTOCOL_VERSION,
                "requestID": request_id_value, "bytesTransferred": bytes_transferred,
                "result": document, "audioPath": str(output_path)}
    finally:
        shutil.rmtree(temporary, ignore_errors=True)


def _ensure_discard_claim(bucket: BucketAccess, request_id_value: str) -> tuple[str | None, bool]:
    """Create the ``discarded`` claim; return ``(claim, failed)`` after any reply loss."""
    name = f"prep/{request_id_value}/claim"
    try:
        bucket.gcloud.run(["storage", "cp", "-", bucket.uri(name), "--if-generation-match=0",
                           "--content-type=text/plain; charset=utf-8", "--quiet"],
                          input_text="discarded", timeout=CALL_TIMEOUT_S, stage="cloud.discard",
                          failure="cloud-job-failed")
        return "discarded", False
    except WorkerError:
        pass
    try:
        text, error = bucket.cat(name, CALL_TIMEOUT_S, "cloud.discard")
    except WorkerError:
        return None, True
    if error is not None:
        return None, True
    content = text.strip()
    if content == "discarded":
        return "discarded", False
    if _NAME.match(content):
        return content, False
    return None, True


def _discard_operation(request: dict) -> dict:
    try:
        request_id_value = request_id(request)
        config = CloudConfig.from_request(request)
    except WorkerError as error:
        return failure("cloud-discard", code_of(error))
    bucket = BucketAccess(_Gcloud(config), config)
    claim, failed = _ensure_discard_claim(bucket, request_id_value)
    if failed:
        return failure("cloud-discard", "discard-unfinished")
    try:
        items, _reason = list_execution_items(bucket.gcloud, timeout=CALL_TIMEOUT_S)
    except WorkerError:
        items = None
    if items is None:
        return failure("cloud-discard", "discard-unfinished")
    matches, unreadable = match_executions(items, request_id_value)
    if unreadable:
        return failure("cloud-discard", "discard-unfinished")
    rows, rows_ok = [], True
    for item in matches:
        try:
            rows.append(execution_row(item))
        except ValueError:
            rows_ok = False
    if not rows_ok:
        return failure("cloud-discard", "discard-unfinished")
    if claim != "discarded":
        row = next((item for item in rows if item["name"] == claim), None)
        # A claimed run missing from the list may still be running, so it is cancelled too.
        if row is None or row["state"] == "running":
            over, last = bucket.cancel_execution(claim)
            if not over:
                return failure("cloud-discard", "discard-unfinished")
            if last is not None:
                rows = [item for item in rows if item["name"] != claim] + [last]
    for name in (f"req/{request_id_value}.json", f"prep/{request_id_value}/status.json",
                 f"prep/{request_id_value}/ready.mp3", f"prep/{request_id_value}/result.json"):
        if not bucket.delete(name, CALL_TIMEOUT_S, "cloud.discard"):
            return failure("cloud-discard", "discard-unfinished")
    return {"ok": True, "operation": "cloud-discard", "protocolVersion": PROTOCOL_VERSION,
            "requestID": request_id_value, "state": "discarded", "executions": rows}


def cloud_prepare(request: dict) -> dict:
    """Answer one cloud prepare operation; failures are structured answers."""
    operation = request.get("operation") if isinstance(request, dict) else None
    handlers = {"cloud-start": _start_operation, "cloud-check": _check_operation,
                "cloud-collect": _collect_operation, "cloud-discard": _discard_operation}
    handler = handlers.get(operation)
    if handler is None:
        return failure(str(operation), "invalid-request")
    try:
        return handler(request)
    except WorkerError as error:
        return operation_failure(operation, code_of(error))
    except Exception:  # noqa: BLE001 - fixed answer, never leak paths or addresses
        return operation_failure(operation, "cloud-job-failed")
