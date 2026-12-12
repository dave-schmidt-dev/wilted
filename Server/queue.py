"""Durable automatic intents, FIFO capacity reservations and progress reads."""

from __future__ import annotations

import json
import sqlite3
from dataclasses import dataclass
from typing import Any

from Server.authority_snapshot import make_snapshot
from Server.authority_store import SQLiteAuthorityStore
from Server.feed_policy import PolicyRejected, evaluate_rules
from Server.store import active_records, ensure_schema, policy_version, read_rules, scope_key


@dataclass(frozen=True, slots=True)
class WorkProgress:
    """Latest safe status for a feed item or poll operation.

    ``transcribed-samples`` and ``prepared-bytes`` use raw unit counts. Their
    ``total`` values are bounds (or the exact source byte count for an uncut
    copy), not estimates of work remaining; consumers should display counts,
    never convert those rows to a percent-complete value.
    """

    state: str
    completed: int
    total: int
    message: str
    updated_at_ms: int


def enqueue_automatic(connection: sqlite3.Connection, scope: dict, item: dict[str, Any],
                      version: str, now_ms: int) -> str:
    """Create one source-bound idempotent automatic intent."""
    intent_id = "auto:" + version.removeprefix("sha256:")
    connection.execute(
        "INSERT INTO feed_intents(owner_id,project_id,feed_id,epoch,episode_id,intent_id,intent_kind,policy_version,state,source_url,source_byte_count,source_fingerprint,created_at_ms) "
        "VALUES(?,?,?,?,?,?,'automatic',?,'queued',?,?,?,?) "
        "ON CONFLICT(owner_id,project_id,feed_id,epoch,episode_id,intent_id) DO UPDATE SET "
        "policy_version=excluded.policy_version,state='queued',source_url=excluded.source_url,"
        "source_byte_count=excluded.source_byte_count,source_fingerprint=excluded.source_fingerprint "
        "WHERE feed_intents.intent_kind='automatic' AND feed_intents.state='superseded' "
        "AND feed_intents.defer_until_ms IS NULL AND feed_intents.defer_reason IS NULL "
        "AND feed_intents.deferral_count=0 AND feed_intents.first_deferred_at_ms IS NULL "
        "AND NOT EXISTS (SELECT 1 FROM feed_leases l WHERE l.owner_id=feed_intents.owner_id "
        "AND l.project_id=feed_intents.project_id AND l.feed_id=feed_intents.feed_id "
        "AND l.epoch=feed_intents.epoch AND l.episode_id=feed_intents.episode_id "
        "AND l.intent_id=feed_intents.intent_id AND l.attempt>0) "
        "AND NOT EXISTS (SELECT 1 FROM feed_originals o WHERE o.owner_id=feed_intents.owner_id "
        "AND o.project_id=feed_intents.project_id AND o.feed_id=feed_intents.feed_id "
        "AND o.epoch=feed_intents.epoch AND o.episode_id=feed_intents.episode_id "
        "AND o.intent_id=feed_intents.intent_id) "
        "AND EXISTS (SELECT 1 FROM feed_catalog c WHERE c.owner_id=feed_intents.owner_id "
        "AND c.project_id=feed_intents.project_id AND c.feed_id=feed_intents.feed_id "
        "AND c.epoch=feed_intents.epoch AND c.episode_id=feed_intents.episode_id "
        "AND c.eligibility='eligible' AND c.decision<>'skip' AND c.duplicate_state<>'same' "
        "AND c.lifecycle NOT IN ('retired','completed','cancelled'))",
        (*scope_key(scope), item["episode_id"], intent_id, version, item["enclosure_url"],
         item["byte_count"], item["fingerprint"], now_ms),
    )
    return intent_id


def _logical_now(connection: sqlite3.Connection, scope: dict, now_ms: int) -> int:
    ensure_schema(connection)
    cursor = connection.execute(
        "UPDATE feed_state SET logical_now_ms=MAX(logical_now_ms,?) WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
        (now_ms, *scope_key(scope)),
    )
    if cursor.rowcount != 1:
        raise ValueError("feed ledger is not initialized")
    return connection.execute(
        "SELECT logical_now_ms FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
        scope_key(scope),
    ).fetchone()["logical_now_ms"]


def seal_expired_reservations(connection: sqlite3.Connection, scope: dict,
                              now_ms: int) -> int:
    """Seal each expired undo reservation once using persisted high-water time."""
    logical = _logical_now(connection, scope, now_ms)
    cursor = connection.execute(
        "UPDATE feed_capacity_reservations SET state='sealed' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
        "AND state='reserved' AND undo_deadline_ms<=?",
        (*scope_key(scope), logical),
    )
    return cursor.rowcount


def active_capacity(connection: sqlite3.Connection, scope: dict, now_ms: int) -> int:
    """Count kept rows occupying capacity plus the strict Undo reservations."""
    seal_expired_reservations(connection, scope, now_ms)
    rows = connection.execute(
        "SELECT COUNT(*) AS count FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
        "AND eligibility='eligible' AND decision='keep' AND lifecycle NOT IN ('waiting_space','retired','completed','cancelled')",
        scope_key(scope),
    ).fetchone()["count"]
    reservations = connection.execute(
        "SELECT COUNT(*) AS count FROM feed_capacity_reservations WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND state='reserved'",
        scope_key(scope),
    ).fetchone()["count"]
    return rows + reservations


def promote_waiting(store: SQLiteAuthorityStore, connection: sqlite3.Connection, scope: dict,
                    snapshot: dict, policy: dict, version: str, now_ms: int) -> tuple[dict, int]:
    """Fill free automatic slots oldest-first and update snapshot atomically."""
    used = active_capacity(connection, scope, now_ms)
    limit = policy.get("keptLimit")
    rows = connection.execute(
        "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
        "AND lifecycle='waiting_space' AND eligibility='eligible' AND decision IN ('undecided','keep') "
        "AND decision_source<>'manual' AND duplicate_state NOT IN ('held','same') AND prepared_revision_id IS NULL "
        "ORDER BY published_ms IS NULL,published_ms,episode_id",
        scope_key(scope),
    ).fetchmany(64)
    records = active_records(snapshot)
    changed_records = False
    rules = read_rules(connection, scope)
    promoted = 0
    for row in rows:
        try:
            action, _ = evaluate_rules(rules, title=row["title"], notes=row["notes"])
        except PolicyRejected:
            connection.execute("UPDATE feed_catalog SET lifecycle='held_for_review',policy_version=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                               (version, *scope_key(scope), row["episode_id"]))
            continue
        if action == "skip":
            connection.execute("UPDATE feed_catalog SET decision='skip',eligibility='excluded',decision_source='automatic-rule',lifecycle='retired',policy_version=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                               (version, *scope_key(scope), row["episode_id"]))
            matched = False
            for record in records:
                if record["kind"] == "episode" and record["id"] == row["episode_id"]:
                    record["episode"]["decision"] = "skip"
                    record["episode"]["eligibility"] = "excluded"
                    changed_records = matched = True
                    break
            if not matched:
                raise ValueError("queued catalog row is missing from snapshot")
            continue
        if not policy["autoKeep"]:
            continue
        if limit is not None and used >= limit:
            break
        decision_source = "automatic-rule" if action == "keep" else "automatic-policy"
        lifecycle = "queued" if policy["autoDownload"] and policy["autoPrepare"] else "present"
        connection.execute(
            "UPDATE feed_catalog SET lifecycle=?,decision='keep',decision_source=?,policy_version=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND lifecycle='waiting_space'",
            (lifecycle, decision_source, version, *scope_key(scope), row["episode_id"]),
        )
        if lifecycle == "queued":
            item = {"episode_id": row["episode_id"], "enclosure_url": row["enclosure_url"],
                    "byte_count": row["byte_count"], "fingerprint": row["fingerprint"]}
            intent_id = enqueue_automatic(connection, scope, item, version, now_ms)
            connection.execute("UPDATE feed_catalog SET intent_id=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                               (intent_id, *scope_key(scope), row["episode_id"]))
        matched = False
        for record in records:
            if record["kind"] == "episode" and record["id"] == row["episode_id"]:
                record["episode"]["decision"] = "keep"
                changed_records = matched = True
                break
        if not matched:
            raise ValueError("queued catalog row is missing from snapshot")
        used += 1
        promoted += 1
    updated = snapshot
    if changed_records:
        replacement = make_snapshot(scope, records)
        updated = store.replace_active_snapshot(connection, scope, snapshot["digest"], replacement)
    return updated, promoted


def reapply_unstarted_automatic(store: SQLiteAuthorityStore, connection: sqlite3.Connection,
                                scope: dict, snapshot: dict, policy: dict,
                                version: str, now_ms: int) -> tuple[dict, int]:
    """Re-evaluate only eligible automatic rows that have never been leased."""
    candidates = connection.execute(
        "SELECT * FROM feed_catalog c WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
        "AND eligibility='eligible' AND decision_source LIKE 'automatic%' "
        "AND lifecycle IN ('queued','waiting_space','held_for_review','present') "
        "AND prepared_revision_id IS NULL AND NOT EXISTS (SELECT 1 FROM feed_leases l "
        "WHERE l.owner_id=c.owner_id AND l.project_id=c.project_id AND l.feed_id=c.feed_id "
        "AND l.epoch=c.epoch AND l.episode_id=c.episode_id AND l.attempt>0) "
        "AND NOT EXISTS (SELECT 1 FROM feed_intents i WHERE i.owner_id=c.owner_id "
        "AND i.project_id=c.project_id AND i.feed_id=c.feed_id AND i.epoch=c.epoch "
        "AND i.episode_id=c.episode_id AND i.intent_kind='manual' "
        "AND i.state IN ('queued','leased','deferred','held_for_review')) "
        "AND NOT EXISTS (SELECT 1 FROM feed_intents i WHERE i.owner_id=c.owner_id "
        "AND i.project_id=c.project_id AND i.feed_id=c.feed_id AND i.epoch=c.epoch "
        "AND i.episode_id=c.episode_id AND i.state='cancelled') "
        "ORDER BY published_ms IS NULL,published_ms,episode_id",
        scope_key(scope),
    ).fetchall()
    if not candidates:
        return snapshot, 0

    rules = read_rules(connection, scope)
    records = active_records(snapshot)
    by_id = {row["episode_id"]: row for row in candidates}
    records_changed = False
    for row in candidates:
        record = next((item for item in records if item["kind"] == "episode" and item["id"] == row["episode_id"]), None)
        if record is None:
            raise ValueError("automatic catalog row is missing from snapshot")
        if record["episode"].get("decision") != "undecided":
            record["episode"]["decision"] = "undecided"
            records_changed = True
        connection.execute(
            "UPDATE feed_catalog SET decision='undecided',decision_source='automatic-policy',"
            "lifecycle='present',intent_id=NULL,policy_version=? WHERE owner_id=? AND project_id=? "
            "AND feed_id=? AND epoch=? AND episode_id=?",
            (version, *scope_key(scope), row["episode_id"]),
        )

    used = active_capacity(connection, scope, now_ms)
    limit = policy.get("keptLimit")
    applied = 0
    for episode_id, row in by_id.items():
        decision = "undecided"
        eligibility = "eligible"
        decision_source = "automatic-policy"
        lifecycle = "present"
        intent_id = None
        try:
            action, _rule_id = evaluate_rules(rules, title=row["title"], notes=row["notes"])
        except PolicyRejected:
            lifecycle = "held_for_review"
        else:
            if action == "skip":
                decision, eligibility = "skip", "excluded"
                decision_source, lifecycle = "automatic-rule", "retired"
            elif row["duplicate_state"] in {"held", "same"}:
                lifecycle = "held_for_review"
            elif policy["autoKeep"]:
                if limit is None or used < limit:
                    decision = "keep"
                    decision_source = "automatic-rule" if action == "keep" else "automatic-policy"
                    lifecycle = "queued" if policy["autoDownload"] and policy["autoPrepare"] else "present"
                    if lifecycle == "queued":
                        intent_id = enqueue_automatic(connection, scope, {
                            "episode_id": episode_id, "enclosure_url": row["enclosure_url"],
                            "byte_count": row["byte_count"], "fingerprint": row["fingerprint"],
                        }, version, now_ms)
                    used += 1
                else:
                    lifecycle = "waiting_space"
        connection.execute(
            "UPDATE feed_catalog SET decision=?,eligibility=?,decision_source=?,lifecycle=?,intent_id=?,policy_version=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
            (decision, eligibility, decision_source, lifecycle, intent_id, version,
             *scope_key(scope), episode_id),
        )
        for record in records:
            if record["kind"] == "episode" and record["id"] == episode_id:
                if record["episode"]["decision"] != decision or record["episode"]["eligibility"] != eligibility:
                    records_changed = True
                record["episode"]["decision"] = decision
                record["episode"]["eligibility"] = eligibility
                break
        applied += 1

    if records_changed:
        snapshot = store.replace_active_snapshot(connection, scope, snapshot["digest"],
                                                 make_snapshot(scope, records))
    return snapshot, applied


def latest_progress(connection: sqlite3.Connection, scope: dict, episode_id: str | None = None) -> WorkProgress | None:
    """Read one bounded generic status without exposing media or source inputs."""
    ensure_schema(connection)
    if episode_id is None:
        row = connection.execute(
            "SELECT state,progress_units,progress_total,message,created_at_ms FROM feed_work_events "
            "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? ORDER BY event_id DESC LIMIT 1",
            scope_key(scope),
        ).fetchone()
    else:
        row = connection.execute(
            "SELECT state,progress_units,progress_total,message,created_at_ms FROM feed_work_events "
            "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? ORDER BY event_id DESC LIMIT 1",
            (*scope_key(scope), episode_id),
        ).fetchone()
    if row is None:
        return None
    return WorkProgress(row["state"], row["progress_units"], row["progress_total"],
                        row["message"], row["created_at_ms"])
