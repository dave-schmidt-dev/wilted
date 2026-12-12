"""Durable, owner-scoped listener operations and replayable receipts."""

from __future__ import annotations

import json
import re
import sqlite3
from typing import Any

from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.catalog import later_tombstone, listener_state, verified_revision_record
from Server.catalog_store import (
    ensure_catalog_schema,
    ensure_episode_order,
    initialize_catalog_scope,
)
from Server.store import scope_key


PAGE_SIZE_MAX = 50
_IDENTITY = re.compile(r"[A-Za-z0-9._:-]{1,512}\Z")
_OPERATION_ID = re.compile(r"[A-Za-z0-9._:-]{1,128}\Z")
_REVISION_ID = re.compile(r"rev-[A-Za-z0-9._:-]{1,124}\Z")
_KINDS = frozenset({"completed", "removed", "restore"})


class IntentRejected(ValueError):
    """A listener operation or receipt cursor has an invalid shape."""


def validate_intent_request(value: Any) -> dict[str, Any]:
    """Validate the closed operation envelope before touching authority state."""
    if not isinstance(value, dict) or set(value) != {
        "scope", "operationID", "episodeID", "revisionID", "kind", "expectedEpoch",
    }:
        raise IntentRejected("invalid_request")
    if (not isinstance(value["operationID"], str) or _OPERATION_ID.fullmatch(value["operationID"]) is None
            or not isinstance(value["episodeID"], str) or _IDENTITY.fullmatch(value["episodeID"]) is None
            or not isinstance(value["revisionID"], str) or _REVISION_ID.fullmatch(value["revisionID"]) is None
            or not isinstance(value["kind"], str) or value["kind"] not in _KINDS
            or type(value["expectedEpoch"]) is not int
            or value["expectedEpoch"] < 0 or value["expectedEpoch"] >= 2**63):
        raise IntentRejected("invalid_request")
    return value


def validate_receipt_request(value: Any) -> tuple[int, int]:
    """Validate a bounded replay cursor for one feed's operation receipts."""
    if not isinstance(value, dict) or set(value) != {"scope", "afterSequence", "pageSize"}:
        raise IntentRejected("invalid_request")
    after = value["afterSequence"]
    size = value["pageSize"]
    if type(after) is not int or after < 0 or after >= 2**63:
        raise IntentRejected("invalid_cursor")
    if type(size) is not int or not 1 <= size <= PAGE_SIZE_MAX:
        raise IntentRejected("invalid_page_size")
    return after, size


def apply_intent(connection: sqlite3.Connection, store: SQLiteAuthorityStore,
                 scope: dict[str, Any], request: dict[str, Any], *, now_ms: int,
                 allow_fixture_provider: bool = False) -> dict[str, Any]:
    """Commit one device operation, its catalog event, and its replay receipt together."""
    value = validate_intent_request(request)
    if value["expectedEpoch"] > scope["epoch"]:
        raise IntentRejected("epoch_scope_mismatch")
    ensure_catalog_schema(connection)
    authority = store._row(connection, scope)
    if authority is None:
        raise AuthorityRejected("unknown_scope")
    store._require_identity(authority, scope)
    if scope["epoch"] > authority["epoch"]:
        raise AuthorityRejected("stale_epoch")

    prior = connection.execute(
        "SELECT * FROM cloud_listener_operations WHERE owner_id=? AND project_id=? AND operation_id=?",
        (scope["ownerID"], scope["projectID"], value["operationID"]),
    ).fetchone()
    if prior is not None:
        if not _same_operation(prior, scope, value):
            raise IntentRejected("operation_conflict")
        return _saved_result(prior)

    active_scope = dict(scope, epoch=authority["epoch"])
    initialize_catalog_scope(connection, active_scope)
    origin_scope = dict(scope, epoch=value["expectedEpoch"])
    verified = verified_revision_record(
        connection, origin_scope, value["episodeID"], value["revisionID"],
        allow_tombstone_override=value["kind"] == "restore",
        allow_fixture_provider=allow_fixture_provider,
    )
    ensure_episode_order(connection, active_scope, value["episodeID"])
    if verified is None:
        result_code = "revision_unavailable"
    else:
        previous = listener_state(connection, active_scope, value["episodeID"], value["revisionID"])
        prior_server_tombstone = later_tombstone(
            connection, active_scope, value["episodeID"], verified[1]["epoch"], value["revisionID"],
        )
        if (previous == "completed" or prior_server_tombstone == "completed") \
                and value["kind"] in {"removed", "restore"}:
            result_code = "already_completed"
        elif value["kind"] == "restore" and previous is None and prior_server_tombstone is None:
            result_code = "already_visible"
        elif authority["phase"] == "activeCloud":
            result_code = "accepted"
        else:
            # A valid late operation remains in the log until the next cloud
            # epoch can project it; callers can replay its receipt meanwhile.
            result_code = "queued"

    cursor = connection.execute(
        "INSERT INTO cloud_listener_operations(owner_id,project_id,feed_id,producer_id,operation_id,episode_id,"
        "revision_id,expected_epoch,accepted_epoch,action,result_code,receipt_json,created_at_ms) "
        "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
        (scope["ownerID"], scope["projectID"], scope["feedID"], scope["producerID"],
         value["operationID"], value["episodeID"], value["revisionID"], value["expectedEpoch"],
         authority["epoch"], value["kind"], result_code, "{}", now_ms),
    )
    receipt = {
        "operationID": value["operationID"],
        "episodeID": value["episodeID"],
        "revisionID": value["revisionID"],
        "kind": value["kind"],
        "expectedEpoch": value["expectedEpoch"],
        "acceptedEpoch": authority["epoch"],
        "resultCode": result_code,
        "serverSequence": int(cursor.lastrowid),
    }
    connection.execute(
        "UPDATE cloud_listener_operations SET receipt_json=? WHERE operation_sequence=?",
        (_canonical_json(receipt), int(cursor.lastrowid)),
    )
    connection.execute(
        "INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind) "
        "VALUES(?,?,?,?,?,'listener')",
        (*scope_key(active_scope), value["episodeID"]),
    )
    return {"protocolVersion": 1, "accepted": True, "receipt": receipt}


def read_receipts(connection: sqlite3.Connection, store: SQLiteAuthorityStore,
                  scope: dict[str, Any], request: dict[str, Any]) -> dict[str, Any]:
    """Return a deterministic bounded page of this feed's durable receipts."""
    after, size = validate_receipt_request(request)
    ensure_catalog_schema(connection)
    authority = store._row(connection, scope)
    if authority is None:
        raise AuthorityRejected("unknown_scope")
    store._require_identity(authority, scope)
    if scope["epoch"] > authority["epoch"]:
        raise AuthorityRejected("stale_epoch")
    key = (scope["ownerID"], scope["projectID"], scope["feedID"], scope["producerID"])
    high_row = connection.execute(
        "SELECT COALESCE(MAX(operation_sequence),0) AS value FROM cloud_listener_operations "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND producer_id=?", key,
    ).fetchone()
    high_water = int(high_row["value"])
    rows = connection.execute(
        "SELECT operation_sequence,receipt_json FROM cloud_listener_operations "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND producer_id=? AND operation_sequence>? "
        "ORDER BY operation_sequence LIMIT ?",
        (*key, after, size + 1),
    ).fetchall()
    selected = rows[:size]
    receipts = [_decode_receipt(row["receipt_json"]) for row in selected]
    next_cursor = int(selected[-1]["operation_sequence"]) if selected else max(after, high_water)
    return {
        "protocolVersion": 1,
        "highWater": high_water,
        "nextCursor": next_cursor,
        "complete": len(rows) <= size,
        "receipts": receipts,
    }


def _same_operation(prior: sqlite3.Row, scope: dict[str, Any], value: dict[str, Any]) -> bool:
    return (
        prior["feed_id"] == scope["feedID"]
        and prior["producer_id"] == scope["producerID"]
        and prior["episode_id"] == value["episodeID"]
        and prior["revision_id"] == value["revisionID"]
        and prior["expected_epoch"] == value["expectedEpoch"]
        and prior["action"] == value["kind"]
    )


def _saved_result(row: sqlite3.Row) -> dict[str, Any]:
    receipt = _decode_receipt(row["receipt_json"])
    return {"protocolVersion": 1, "accepted": True, "receipt": receipt}


def _decode_receipt(value: str) -> dict[str, Any]:
    try:
        receipt = json.loads(value)
    except (TypeError, json.JSONDecodeError) as error:
        raise IntentRejected("receipt_corrupt") from error
    required = {"operationID", "episodeID", "revisionID", "kind", "expectedEpoch", "acceptedEpoch",
                "resultCode", "serverSequence"}
    if not isinstance(receipt, dict) or set(receipt) != required:
        raise IntentRejected("receipt_corrupt")
    return receipt


def _canonical_json(value: dict[str, Any]) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False)
