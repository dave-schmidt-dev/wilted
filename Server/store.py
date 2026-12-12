"""Auxiliary feed catalog and durable worker ledger on authority transactions."""

from __future__ import annotations

import json
import sqlite3
from typing import Any

from Server.authority_snapshot import SnapshotError, make_snapshot, validate_snapshot
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.feed_policy import MatchRule, policy_digest


class FeedStoreError(ValueError):
    """The durable feed ledger is incomplete or cannot be changed safely."""


SCHEMA = (
    """CREATE TABLE IF NOT EXISTS feed_state (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, producer_id TEXT NOT NULL,
       epoch INTEGER NOT NULL, canonical_url TEXT NOT NULL, etag TEXT, cursor_sequence INTEGER NOT NULL DEFAULT 0,
       initial_sync_complete INTEGER NOT NULL DEFAULT 0, policy_version TEXT NOT NULL, last_poll_ms INTEGER,
       polling_stopped INTEGER NOT NULL DEFAULT 0, logical_now_ms INTEGER NOT NULL DEFAULT 0,
       applied_policy_version TEXT NOT NULL, subscription_horizon_ms INTEGER,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch))""",
    """CREATE TABLE IF NOT EXISTS feed_catalog (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       episode_id TEXT NOT NULL, title TEXT NOT NULL, notes TEXT NOT NULL, guid TEXT, enclosure_url TEXT NOT NULL,
       published_ms INTEGER, duration_ms INTEGER, byte_count INTEGER, fingerprint TEXT NOT NULL,
       eligibility TEXT NOT NULL, decision TEXT NOT NULL, decision_source TEXT NOT NULL,
       duplicate_state TEXT NOT NULL, duplicate_members TEXT NOT NULL, lifecycle TEXT NOT NULL,
       policy_version TEXT NOT NULL, intent_id TEXT, prepared_revision_id TEXT, sequence INTEGER NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id))""",
    """CREATE TABLE IF NOT EXISTS feed_baseline (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       episode_id TEXT NOT NULL, fingerprint TEXT NOT NULL, published_ms INTEGER, duration_ms INTEGER,
       byte_count INTEGER, duplicate_state TEXT NOT NULL, duplicate_members TEXT NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id))""",
    """CREATE TABLE IF NOT EXISTS feed_rules (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       ordinal INTEGER NOT NULL, rule_json TEXT NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,ordinal))""",
    """CREATE TABLE IF NOT EXISTS feed_poll_receipts (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       etag TEXT NOT NULL, cursor_sequence INTEGER NOT NULL, snapshot_digest TEXT NOT NULL,
       admitted_count INTEGER NOT NULL, created_at_ms INTEGER NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,etag))""",
    """CREATE TABLE IF NOT EXISTS feed_request_ids (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, request_id TEXT NOT NULL, feed_id TEXT NOT NULL,
       epoch INTEGER NOT NULL, episode_id TEXT NOT NULL, intent_id TEXT NOT NULL, created_at_ms INTEGER NOT NULL,
       PRIMARY KEY(owner_id,project_id,request_id))""",
    """CREATE TABLE IF NOT EXISTS feed_capacity_reservations (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       operation_id TEXT NOT NULL, episode_id TEXT NOT NULL, created_at_ms INTEGER NOT NULL,
       undo_deadline_ms INTEGER NOT NULL, state TEXT NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,operation_id))""",
    """CREATE TABLE IF NOT EXISTS feed_decision_receipts (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       operation_id TEXT NOT NULL, episode_id TEXT NOT NULL, action TEXT NOT NULL, result_json TEXT NOT NULL,
       created_at_ms INTEGER NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,operation_id))""",
    """CREATE TABLE IF NOT EXISTS feed_intents (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       episode_id TEXT NOT NULL, intent_id TEXT NOT NULL, intent_kind TEXT NOT NULL,
       policy_version TEXT NOT NULL, state TEXT NOT NULL, source_url TEXT NOT NULL,
       source_byte_count INTEGER, source_fingerprint TEXT NOT NULL, created_at_ms INTEGER NOT NULL,
       defer_until_ms INTEGER, defer_reason TEXT, deferral_count INTEGER NOT NULL DEFAULT 0,
       first_deferred_at_ms INTEGER,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id,intent_id))""",
    """CREATE TABLE IF NOT EXISTS feed_leases (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, producer_id TEXT NOT NULL,
       epoch INTEGER NOT NULL, episode_id TEXT NOT NULL, intent_id TEXT NOT NULL, token TEXT NOT NULL,
       request_id TEXT NOT NULL, attempt INTEGER NOT NULL, status TEXT NOT NULL, expires_at_ms INTEGER NOT NULL,
       policy_version TEXT NOT NULL, original_key TEXT, original_generation INTEGER, original_hash TEXT,
       original_length INTEGER, started_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
       execution_claimed INTEGER NOT NULL DEFAULT 0, active_ms INTEGER NOT NULL DEFAULT 0,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id,intent_id), UNIQUE(token))""",
    """CREATE INDEX IF NOT EXISTS feed_lease_worker_idx ON feed_leases(status,expires_at_ms)""",
    """CREATE UNIQUE INDEX IF NOT EXISTS feed_single_active_lease ON feed_leases(owner_id,project_id,feed_id,epoch)
       WHERE status='leased'""",
    """CREATE TABLE IF NOT EXISTS feed_originals (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       episode_id TEXT NOT NULL, intent_id TEXT NOT NULL, object_key TEXT NOT NULL, generation INTEGER NOT NULL,
       content_hash TEXT NOT NULL, byte_count INTEGER NOT NULL, etag TEXT,
       content_type TEXT NOT NULL DEFAULT 'application/octet-stream',
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id,intent_id),
       UNIQUE(owner_id,project_id,feed_id,epoch,object_key))""",
    """CREATE TABLE IF NOT EXISTS feed_revisions (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       episode_id TEXT NOT NULL, intent_id TEXT NOT NULL, policy_version TEXT NOT NULL,
       revision_id TEXT NOT NULL, object_key TEXT NOT NULL, generation INTEGER NOT NULL,
       content_hash TEXT NOT NULL, byte_count INTEGER NOT NULL, pipeline_revision TEXT NOT NULL,
       source_hash TEXT NOT NULL, published_at_ms INTEGER NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id,intent_id,policy_version),
       UNIQUE(owner_id,project_id,feed_id,epoch,revision_id))""",
    """CREATE TABLE IF NOT EXISTS feed_revision_candidates (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       episode_id TEXT NOT NULL, intent_id TEXT NOT NULL, policy_version TEXT NOT NULL,
       revision_id TEXT NOT NULL, object_key TEXT NOT NULL, generation INTEGER,
       content_hash TEXT NOT NULL, byte_count INTEGER NOT NULL, source_hash TEXT NOT NULL,
       pipeline_revision TEXT NOT NULL, state TEXT NOT NULL,
       reserved_at_ms INTEGER NOT NULL, uploaded_at_ms INTEGER,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,object_key))""",
    """CREATE TABLE IF NOT EXISTS feed_checkpoints (
       owner_id TEXT NOT NULL, project_id TEXT NOT NULL, feed_id TEXT NOT NULL, epoch INTEGER NOT NULL,
       episode_id TEXT NOT NULL, intent_id TEXT NOT NULL, stage TEXT NOT NULL, checkpoint_key TEXT NOT NULL,
       state TEXT NOT NULL, payload_json TEXT NOT NULL, payload_sha256 TEXT NOT NULL, updated_at_ms INTEGER NOT NULL,
       PRIMARY KEY(owner_id,project_id,feed_id,epoch,episode_id,intent_id,stage,checkpoint_key))""",
    """CREATE TABLE IF NOT EXISTS feed_work_events (
       event_id INTEGER PRIMARY KEY AUTOINCREMENT, owner_id TEXT NOT NULL, project_id TEXT NOT NULL,
       feed_id TEXT NOT NULL, epoch INTEGER NOT NULL, episode_id TEXT NOT NULL, intent_id TEXT NOT NULL,
       state TEXT NOT NULL, progress_units INTEGER NOT NULL, progress_total INTEGER NOT NULL,
       message TEXT NOT NULL, created_at_ms INTEGER NOT NULL)""",
)


def ensure_schema(connection: sqlite3.Connection) -> None:
    """Create auxiliary tables transactionally on the authority connection."""
    if not connection.in_transaction:
        raise AuthorityRejected("transaction_required")
    for statement in SCHEMA:
        connection.execute(statement)
    lease_columns = {row["name"] for row in connection.execute("PRAGMA table_info(feed_leases)")}
    if "execution_claimed" not in lease_columns:
        connection.execute("ALTER TABLE feed_leases ADD COLUMN execution_claimed INTEGER NOT NULL DEFAULT 0")
    if "active_ms" not in lease_columns:
        connection.execute("ALTER TABLE feed_leases ADD COLUMN active_ms INTEGER NOT NULL DEFAULT 0")
    feed_state_columns = {row["name"] for row in connection.execute("PRAGMA table_info(feed_state)")}
    if "subscription_horizon_ms" not in feed_state_columns:
        connection.execute("ALTER TABLE feed_state ADD COLUMN subscription_horizon_ms INTEGER")
    original_columns = {row["name"] for row in connection.execute("PRAGMA table_info(feed_originals)")}
    if "content_type" not in original_columns:
        connection.execute("ALTER TABLE feed_originals ADD COLUMN content_type TEXT NOT NULL DEFAULT 'application/octet-stream'")
    revision_columns = {row["name"] for row in connection.execute("PRAGMA table_info(feed_revisions)")}
    if "manifest_json" not in revision_columns:
        connection.execute("ALTER TABLE feed_revisions ADD COLUMN manifest_json TEXT NOT NULL DEFAULT '{}'")
    if "manifest_sha256" not in revision_columns:
        connection.execute("ALTER TABLE feed_revisions ADD COLUMN manifest_sha256 TEXT NOT NULL DEFAULT ''")
    if "duration_ms" not in revision_columns:
        connection.execute("ALTER TABLE feed_revisions ADD COLUMN duration_ms INTEGER NOT NULL DEFAULT 0")
    intent_columns = {row["name"] for row in connection.execute("PRAGMA table_info(feed_intents)")}
    if "defer_until_ms" not in intent_columns:
        connection.execute("ALTER TABLE feed_intents ADD COLUMN defer_until_ms INTEGER")
    if "defer_reason" not in intent_columns:
        connection.execute("ALTER TABLE feed_intents ADD COLUMN defer_reason TEXT")
    if "deferral_count" not in intent_columns:
        connection.execute("ALTER TABLE feed_intents ADD COLUMN deferral_count INTEGER NOT NULL DEFAULT 0")
    if "first_deferred_at_ms" not in intent_columns:
        connection.execute("ALTER TABLE feed_intents ADD COLUMN first_deferred_at_ms INTEGER")


def json_text(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def active_records(current_snapshot: dict[str, Any]) -> list[dict[str, Any]]:
    """Return a validated current snapshot's records for one atomic rewrite."""
    return [json.loads(json_text(record)) for record in validate_snapshot(current_snapshot)["records"]]


def replace_snapshot(store: SQLiteAuthorityStore, connection: sqlite3.Connection,
                     scope: dict[str, Any], current: dict[str, Any], records: list[dict[str, Any]]) -> dict[str, Any]:
    """CAS a materialized feed change while its catalog rows are still locked."""
    try:
        replacement = make_snapshot(scope, records)
        return store.replace_active_snapshot(connection, scope, current["digest"], replacement)
    except (SnapshotError, AuthorityRejected):
        raise


def scope_key(scope: dict[str, Any]) -> tuple[str, str, str, int]:
    return scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]


def require_consent_baseline(snapshot: dict[str, Any]) -> dict[str, dict[str, Any]]:
    """Require a complete snapshot with explicit per-row duplicate state."""
    validated = validate_snapshot(snapshot)
    episodes: dict[str, dict[str, Any]] = {}
    for record in validated["records"]:
        if record["kind"] != "episode":
            continue
        episode = record["episode"]
        # validate_snapshot already checks these closed, typed fields. Repeat
        # presence checks here because these values are the consented baseline.
        if not all(name in episode for name in (
                "fingerprint", "eligibility", "duplicateState", "duplicateMembers")):
            raise FeedStoreError("incomplete_consent_baseline")
        if episode.get("duplicateState") == "held" and len(episode.get("duplicateMembers", [])) < 2:
            raise FeedStoreError("incomplete_consent_baseline")
        episodes[episode["episodeID"]] = episode
    return episodes


def materialized_episode_records(snapshot: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {record["id"]: record for record in snapshot["records"] if record["kind"] == "episode"}


def require_current_epoch(connection: sqlite3.Connection, scope: dict[str, Any]) -> None:
    """Confirm this queue ledger has been initialized for this exact epoch."""
    row = connection.execute(
        "SELECT epoch FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
        scope_key(scope),
    ).fetchone()
    if row is None:
        raise FeedStoreError("feed_ledger_not_initialized")


def policy_version(connection: sqlite3.Connection, scope: dict[str, Any], snapshot: dict[str, Any]) -> str:
    """Bind queue intent to both immutable policy and ordered rules."""
    base = next(record["policy"] for record in snapshot["records"] if record["kind"] == "policy")
    ensure_schema(connection)
    rows = connection.execute(
        "SELECT rule_json FROM feed_rules WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? ORDER BY ordinal",
        scope_key(scope),
    ).fetchall()
    rules = [json.loads(row["rule_json"]) for row in rows]
    return policy_digest({"policy": base, "rules": rules})


def read_rules(connection: sqlite3.Connection, scope: dict[str, Any]) -> list[MatchRule]:
    """Read the persisted ordered rule set inside the caller's transaction."""
    ensure_schema(connection)
    rows = connection.execute(
        "SELECT rule_json FROM feed_rules WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? ORDER BY ordinal",
        scope_key(scope),
    ).fetchall()
    result: list[MatchRule] = []
    for row in rows:
        value = json.loads(row["rule_json"])
        result.append(MatchRule(value["id"], value["field"], value["includePattern"],
                                value.get("excludePattern"), value["action"], value["enabled"]))
    return result
