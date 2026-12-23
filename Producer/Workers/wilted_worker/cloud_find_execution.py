"""Questions the app asks the worker about a Cloud job it cannot see (``cloud-reconcile``).

The app owns the spend ledger and the worker only answers. ``findExecution`` lists the job's
executions and looks for the request ID in each execution's container args (or in the
``WILTED_REQUEST_ID`` variable the worker also sets), so the app can tell "submitted, reply
lost" from "never submitted". ``reuseRequestID`` is in ``cloud_reuse``.

Only ``absent`` lets the app release a reservation. Anything it cannot read is ``unknown``,
which never releases one.

``gcloud run jobs executions list --format=json`` is documented as a JSON array of Execution
resources shaped like ``executions describe``: ``metadata.name``, ``metadata.creationTimestamp``
and the container ``args`` under ``spec.template.spec.containers``. The real output has not been
checked against a live project yet (a joint test after ship), so any other shape is ``unknown``.
"""
from __future__ import annotations

import json
import re
from typing import Any

from . import reporting as _worker_reporting
from .cloud_transcript import (
    CALL_TIMEOUT_S,
    MAX_RESULT_BYTES,
    CloudConfig,
    _fail,
    _Gcloud,
    _NAME,
    _parse_time,
)
from .reporting import WorkerError

REQUEST_ID_ENV = "WILTED_REQUEST_ID"
_REQUEST_ID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z")
# An execution created this long before the entry's start still counts as "after" it.
CLOCK_SLACK_S = 120.0
_MAX_DEPTH = 12


def _walk(value: Any, depth: int = 0):
    """Every dict inside ``value``, to a bounded depth."""
    if depth > _MAX_DEPTH:
        return
    if isinstance(value, dict):
        yield value
        for child in value.values():
            yield from _walk(child, depth + 1)
    elif isinstance(value, list):
        for child in value:
            yield from _walk(child, depth + 1)


def _inspect(item: dict, request_id: str) -> tuple[bool, bool]:
    """``(args_readable, matches)`` for one execution."""
    readable = matches = False
    for node in _walk(item):
        args = node.get("args")
        if isinstance(args, list) and all(isinstance(a, str) for a in args) and args:
            readable = True
            matches = matches or request_id in args
        env = node.get("env")
        if isinstance(env, list):
            for variable in env:
                if (isinstance(variable, dict) and variable.get("name") == REQUEST_ID_ENV
                        and variable.get("value") == request_id):
                    matches = True
    return readable, matches


def _items(text: str) -> list | None:
    try:
        document = json.loads(text)
    except ValueError:
        return None
    if isinstance(document, dict) and isinstance(document.get("items"), list):
        document = document["items"]
    return document if isinstance(document, list) else None


def list_execution_items(gcloud: _Gcloud, timeout: float = CALL_TIMEOUT_S) -> tuple[list | None, str | None]:
    """The job's execution list, or ``None`` with the reason it could not be read."""
    try:
        text = gcloud.run(["run", "jobs", "executions", "list", "--job", gcloud.config.job,
                           "--region", gcloud.config.region, "--format=json"],
                          timeout=timeout, stage="cloud.find", failure="cloud-job-failed")
    except WorkerError as error:
        return None, error.code
    items = _items(text) if len(text) <= MAX_RESULT_BYTES else None
    return (items, None) if items is not None else (None, "unreadable-list")


def match_executions(items: list, request_id: str, started_at: float | None = None) -> tuple[list[dict], bool]:
    """Every execution list item carrying ``request_id``, and whether any entry was unreadable."""
    found: list[dict] = []
    unreadable = False
    for item in items:
        metadata = item.get("metadata") if isinstance(item, dict) else None
        name = metadata.get("name") if isinstance(metadata, dict) else None
        if not isinstance(name, str) or not _NAME.match(name):
            # An entry with no usable name could be the one we look for.
            unreadable = True
            continue
        readable, matches = _inspect(item, request_id)
        if matches:
            found.append(item)
            continue
        created = _parse_time(metadata.get("creationTimestamp"))
        after_start = created is None or started_at is None or created >= started_at - CLOCK_SLACK_S
        if after_start and not readable:
            unreadable = True
    return found, unreadable


def find_execution(gcloud: _Gcloud, request_id: str, started_at: float | None) -> dict:
    """``found`` (with the name), ``absent`` or ``unknown`` for one request ID."""
    items, reason = list_execution_items(gcloud)
    if items is None:
        return {"outcome": "unknown", "reason": reason}
    matches, unreadable = match_executions(items, request_id, started_at)
    if matches:
        return {"outcome": "found", "executionName": matches[0]["metadata"]["name"]}
    if unreadable:
        return {"outcome": "unknown", "reason": "unreadable-args"}
    return {"outcome": "absent"}


def cloud_reconcile(request: dict) -> dict:
    """Answer one ``operation: cloud-reconcile`` request. Raises ``WorkerError`` for a bad request."""
    request_id = request.get("requestID")
    if not isinstance(request_id, str) or not _REQUEST_ID.match(request_id):
        raise _fail("invalid-request", "cloud-reconcile requires a requestID")
    mode = request.get("mode")
    if mode == "findExecution":
        started = request.get("startedAt")
        answer = find_execution(_Gcloud(CloudConfig.from_request(request)), request_id,
                                float(started) if type(started) in (int, float) else None)
        _worker_reporting.progress(
            f"cloud.{answer['outcome']}", answer.get("reason") or answer["outcome"], request_id=request_id,
            execution_name=answer.get("executionName"))
    elif mode == "reuseRequestID":
        from .cloud_reuse import reuse_request_id
        answer = reuse_request_id(request, request_id)
    else:
        raise _fail("invalid-request", "cloud-reconcile mode is not known")
    return {"ok": True, "operation": "cloud-reconcile", "mode": mode, "requestID": request_id, **answer}
