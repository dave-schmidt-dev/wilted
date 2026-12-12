"""Versioned, typed preparation-authority transfer snapshot wire contract."""

from __future__ import annotations

import hashlib
import json
import re
import unicodedata
from typing import Any


PROTOCOL_VERSION = 1
SCHEMA_VERSION = 1
MAX_RECORDS = 100_000
MAX_RECORD_BYTES = 1_950_000
_DIGEST = re.compile(r"sha256:[0-9a-f]{64}\Z")
_REVISION = re.compile(r"rev-[A-Za-z0-9._:-]{1,124}\Z")
_SCOPE_ID = re.compile(r"[A-Za-z0-9._:-]{1,512}\Z")


class SnapshotError(ValueError):
    """The authority snapshot is malformed, incomplete, or tampered."""


def canonical_bytes(value: Any) -> bytes:
    """Match Swift JSONEncoder sorted keys and unescaped slashes."""
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def digest(value: Any) -> str:
    return "sha256:" + hashlib.sha256(canonical_bytes(value)).hexdigest()


def _keys(value: Any, required: set[str], optional: set[str] = frozenset()) -> None:
    if not isinstance(value, dict) or not required.issubset(value) or not set(value).issubset(required | optional):
        raise SnapshotError("unexpected wire fields")


def _identity(value: Any, *, maximum: int = 512) -> bool:
    return (
        isinstance(value, str)
        and bool(value)
        and len(value.encode("utf-8")) <= maximum
        and all(unicodedata.category(ch) not in {"Cc", "Cf", "Zl", "Zp"} for ch in value)
    )


def validate_scope(scope: Any) -> dict[str, Any]:
    fields = {"ownerID", "projectID", "producerID", "feedID", "epoch", "protocolVersion"}
    _keys(scope, fields)
    if not all(isinstance(scope[name], str) and _SCOPE_ID.fullmatch(scope[name])
               for name in fields - {"epoch", "protocolVersion"}):
        raise SnapshotError("invalid authority scope")
    epoch = scope["epoch"]
    version = scope["protocolVersion"]
    if type(epoch) is not int or epoch < 0 or epoch >= 2**63 or type(version) is not int or version != PROTOCOL_VERSION:
        raise SnapshotError("unsupported authority epoch or protocol")
    return dict(scope)


def _nonnegative(value: Any) -> bool:
    return value is None or (type(value) is int and 0 <= value < 2**63)


def _validate_episode(record: dict[str, Any]) -> None:
    required = {"episodeID", "fingerprint", "eligibility", "decision", "duplicateState", "duplicateMembers"}
    optional = {"publishedAtMilliseconds", "durationMilliseconds", "byteCount", "preparedRevisionID"}
    _keys(record["episode"], required, optional)
    episode = record["episode"]
    if not _identity(episode["episodeID"]) or episode["episodeID"] != record["id"]:
        raise SnapshotError("episode identity mismatch")
    if not isinstance(episode["fingerprint"], str) or not _DIGEST.fullmatch(episode["fingerprint"]):
        raise SnapshotError("invalid fingerprint digest")
    if any(not _nonnegative(episode.get(name)) for name in ("publishedAtMilliseconds", "durationMilliseconds", "byteCount")):
        raise SnapshotError("invalid episode measurement")
    eligibility = episode["eligibility"]
    if not isinstance(eligibility, str) or eligibility not in {"eligible", "excluded"}:
        raise SnapshotError("invalid episode eligibility")
    decision = episode["decision"]
    if not isinstance(decision, str) or decision not in {"undecided", "keep", "skip"}:
        raise SnapshotError("invalid episode decision")
    state = episode["duplicateState"]
    members = episode["duplicateMembers"]
    if (not isinstance(state, str) or state not in {"none", "held", "same", "different"}
            or not isinstance(members, list) or any(not isinstance(member, str) for member in members)):
        raise SnapshotError("invalid duplicate state")
    if members != sorted(set(members)) or not all(_identity(member) for member in members):
        raise SnapshotError("invalid duplicate members")
    if (state == "none" and members) or (state != "none" and (len(members) < 2 or episode["episodeID"] not in members)):
        raise SnapshotError("missing duplicate members")
    revision = episode.get("preparedRevisionID")
    if revision is not None and (not isinstance(revision, str) or not _REVISION.fullmatch(revision)):
        raise SnapshotError("invalid prepared revision")


def _validate_cursor(record: dict[str, Any]) -> None:
    _keys(record["cursor"], {"sequence", "admission"}, {"tokenDigest"})
    cursor = record["cursor"]
    if type(cursor["sequence"]) is not int or cursor["sequence"] < 0 or cursor["sequence"] >= 2**63:
        raise SnapshotError("invalid feed cursor")
    if cursor["admission"] != "incremental":
        raise SnapshotError("historic backfill is not authorized")
    token_digest = cursor.get("tokenDigest")
    if token_digest is not None and (not isinstance(token_digest, str) or not _DIGEST.fullmatch(token_digest)):
        raise SnapshotError("invalid cursor digest")


def _validate_policy(record: dict[str, Any]) -> None:
    fields = {"autoKeep", "autoDownload", "autoPrepare", "removeAds", "timezone"}
    optional = {"keptLimit", "offPeakStartMinute", "offPeakEndMinute", "adFree",
                "removeSelfPromotion", "cloudLabellingApproved", "cloudLabelProvider"}
    _keys(record["policy"], fields, optional)
    policy = record["policy"]
    if any(type(policy[name]) is not bool for name in ("autoKeep", "autoDownload", "autoPrepare", "removeAds")):
        raise SnapshotError("invalid feed policy flags")
    for name in ("adFree", "removeSelfPromotion", "cloudLabellingApproved"):
        if name in policy and type(policy[name]) is not bool:
            raise SnapshotError("invalid label consent flag")
    provider = policy.get("cloudLabelProvider")
    if "cloudLabelProvider" in policy and (type(provider) is not str or provider != "fixture"):
        raise SnapshotError("unsupported label provider")
    ad_free = policy.get("adFree") is True
    approved = policy.get("cloudLabellingApproved") is True
    if policy.get("removeSelfPromotion") is True and (not policy["removeAds"] or ad_free):
        raise SnapshotError("contradictory self-promotion policy")
    if approved and (not policy["removeAds"] or policy.get("adFree") is not False
                     or provider != "fixture"):
        raise SnapshotError("incomplete label approval")
    if provider is not None and not approved:
        raise SnapshotError("label provider without approval")
    limit = policy.get("keptLimit")
    if limit is not None and (type(limit) is not int or not 1 <= limit <= 100_000):
        raise SnapshotError("invalid kept limit")
    timezone = policy["timezone"]
    if not _identity(timezone, maximum=128):
        raise SnapshotError("invalid policy timezone")
    start, end = policy.get("offPeakStartMinute"), policy.get("offPeakEndMinute")
    if (start is None) != (end is None):
        raise SnapshotError("incomplete off-peak window")
    if any(value is not None and (type(value) is not int or not 0 <= value < 1440) for value in (start, end)):
        raise SnapshotError("invalid off-peak window")


def validate_record(record: Any) -> None:
    if not isinstance(record, dict):
        raise SnapshotError("snapshot record is not an object")
    kind = record.get("kind")
    if not isinstance(kind, str):
        raise SnapshotError("unsupported snapshot record kind")
    payload = {"episode": "episode", "cursor": "cursor", "policy": "policy"}.get(kind)
    if payload is None:
        raise SnapshotError("unsupported snapshot record kind")
    _keys(record, {"id", "kind", payload})
    if not _identity(record["id"]):
        raise SnapshotError("invalid snapshot record ID")
    if kind == "episode":
        _validate_episode(record)
    elif kind == "cursor":
        if record["id"] != "feed-cursor":
            raise SnapshotError("invalid cursor record ID")
        _validate_cursor(record)
    else:
        if record["id"] != "feed-policy":
            raise SnapshotError("invalid policy record ID")
        _validate_policy(record)


def validate_snapshot(value: Any, expected_scope: dict[str, Any] | None = None) -> dict[str, Any]:
    _keys(value, {"schemaVersion", "scope", "complete", "records", "recordCount", "digest"})
    scope = validate_scope(value["scope"])
    if expected_scope is not None and scope != validate_scope(expected_scope):
        raise SnapshotError("wrong snapshot scope")
    if type(value["schemaVersion"]) is not int or value["schemaVersion"] != SCHEMA_VERSION:
        raise SnapshotError("unsupported snapshot version")
    records = value["records"]
    if value["complete"] is not True or not isinstance(records, list) or len(records) > MAX_RECORDS:
        raise SnapshotError("incomplete or oversized snapshot")
    try:
        record_bytes = canonical_bytes(records)
    except (TypeError, ValueError, RecursionError) as error:
        raise SnapshotError("invalid snapshot records") from error
    if len(record_bytes) > MAX_RECORD_BYTES:
        raise SnapshotError("snapshot records exceed byte limit")
    if type(value["recordCount"]) is not int or value["recordCount"] != len(records):
        raise SnapshotError("snapshot count mismatch")
    if not isinstance(value["digest"], str) or not _DIGEST.fullmatch(value["digest"]):
        raise SnapshotError("invalid snapshot digest")
    ids: list[str] = []
    episode_count = 0
    episode_ids: set[str] = set()
    for record in records:
        validate_record(record)
        ids.append(record["id"])
        if record["kind"] == "episode":
            episode_ids.add(record["episode"]["episodeID"])
            episode_count += 1
    if ids != sorted(ids) or len(set(ids)) != len(ids):
        raise SnapshotError("snapshot IDs are duplicate or unordered")
    if sum(record["kind"] == "cursor" for record in records) != 1:
        raise SnapshotError("snapshot needs one cursor")
    if sum(record["kind"] == "policy" for record in records) != 1:
        raise SnapshotError("snapshot needs one policy")
    if any(not set(record["episode"]["duplicateMembers"]).issubset(episode_ids)
           for record in records if record["kind"] == "episode"):
        raise SnapshotError("duplicate member is absent from snapshot")
    body = {
        "schemaVersion": SCHEMA_VERSION,
        "scope": scope,
        "complete": True,
        "records": records,
        "recordCount": len(records),
    }
    if digest(body) != value["digest"]:
        raise SnapshotError("snapshot digest mismatch")
    return dict(value)


def make_snapshot(scope: dict[str, Any], records: list[dict[str, Any]]) -> dict[str, Any]:
    """Build and validate the canonical transfer snapshot from typed rows."""
    validated_scope = validate_scope(scope)
    ordered = sorted(records, key=lambda record: record.get("id", ""))
    body = {"schemaVersion": SCHEMA_VERSION, "scope": validated_scope, "complete": True,
            "records": ordered, "recordCount": len(ordered)}
    result = dict(body, digest=digest(body))
    return validate_snapshot(result, validated_scope)


def rebind_snapshot(value: dict[str, Any], new_scope: dict[str, Any]) -> dict[str, Any]:
    """Keep records exact while binding their digest to the next authority epoch."""
    validate_snapshot(value)
    return make_snapshot(new_scope, value["records"])
