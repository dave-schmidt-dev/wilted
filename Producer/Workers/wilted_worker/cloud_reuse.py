"""Reuse a paid Cloud result: download ``out/<id>.json``, validate it, save it. No upload, no execute.

The app asks for this before a retry when an earlier run paid for an execution but never saved
its transcript (a local save failed, or the app quit first). The audio is decoded again, which
costs no Cloud money, so the result is checked against this very audio exactly as a fresh
run's result is; a result for other audio or another image is refused, never saved.
"""
from __future__ import annotations

import shutil
import tempfile
from pathlib import Path

from . import cloud_transcript as _cloud
from . import reporting as _worker_reporting
from .cloud_transcript import (
    BYTES_PER_SECOND,
    CALL_TIMEOUT_S,
    MAX_RESULT_BYTES,
    TRANSFER_TIMEOUT_S,
    UNUSABLE_RESULT_CODES,
    CloudConfig,
    TranscriptStore,
    _fail,
    _Gcloud,
    _MISSING,
    _delete_objects,
    _validate_result,
    saved_cloud_result,
)
from .reporting import WorkerError


def reuse_request_id(request: dict, request_id: str) -> dict:
    """Save the result of an earlier execution. Returns ``{"outcome": ...}``.

    ``saved``: the transcript is in the store (it already was, or this call saved it).
    ``missing``: the result object is gone (the bucket's lifecycle removed it), so only a new
    run can transcribe. ``unusable``: the result can never validate for this audio and image.
    A decode failure raises ``audio-decode-failed``; it is never a Cloud fault.
    """
    source_hash = request.get("sourceHash")
    if not isinstance(source_hash, str) or not source_hash:
        raise _fail("invalid-request", "reuse requires sourceHash")
    config = CloudConfig.from_request(request)
    gcloud = _Gcloud(config)
    store = TranscriptStore(config.store_directory)
    existing = store.load(source_hash, config.image_digest)
    if existing is not None:
        saved_cloud_result(gcloud, request_id, len(existing))
        return {"outcome": "saved"}
    work_dir = Path(request.get("workDir") or tempfile.gettempdir()) / "wilted-pipeline"
    work_dir.mkdir(parents=True, exist_ok=True)
    scratch = Path(tempfile.mkdtemp(prefix="cloud-reuse-", dir=work_dir))
    try:
        _, sha256, size = _cloud._prepare_pcm(Path(request["audioPath"]), scratch)
        duration = size / BYTES_PER_SECOND
        result = scratch / "result.json"
        _worker_reporting.progress("cloud.download", gcloud.uri("out", request_id), 0.0)
        try:
            gcloud.run(["storage", "cp", gcloud.uri("out", request_id), str(result), "--quiet"],
                       timeout=TRANSFER_TIMEOUT_S, stage="cloud.download", failure="cloud-job-failed")
        except WorkerError as error:
            if _MISSING.search(str(error)):
                return {"outcome": "missing"}
            raise
        try:
            if result.stat().st_size > MAX_RESULT_BYTES:
                raise _fail("cloud-result-invalid", "the cloud result is larger than allowed")
            segments = _validate_result(
                result.read_text(encoding="utf-8", errors="strict"), request_id=request_id, sha256=sha256,
                byte_count=size, duration=duration, image_digest=config.image_digest, audio_duration=duration)
        except (UnicodeDecodeError, WorkerError) as error:
            if isinstance(error, WorkerError) and error.code not in UNUSABLE_RESULT_CODES:
                raise
            _delete_objects(gcloud, request_id, CALL_TIMEOUT_S, ("out",))
            return {"outcome": "unusable"}
        try:
            store.save(source_hash, config.image_digest, segments,
                       {"requestID": request_id, "imageDigest": config.image_digest, "reused": True})
        except OSError as error:
            raise _fail("cloud-store-unavailable", "the cloud transcript could not be saved") from error
        saved_cloud_result(gcloud, request_id, len(segments))
        return {"outcome": "saved"}
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
