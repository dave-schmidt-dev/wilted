"""Idempotent manual decisions, duplicate resolutions, rules and Undo slots."""

from __future__ import annotations

import json
import sqlite3
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Callable, Iterable

from Server.authority_snapshot import make_snapshot
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.feed_policy import MatchRule, PolicyRejected, evaluate_rules, validate_rules
from Server.queue import (active_capacity, enqueue_automatic, latest_progress,
                          promote_waiting, reapply_unstarted_automatic)
from Server.store import (ensure_schema, json_text, policy_version, read_rules,
                          require_current_epoch, scope_key)


UNDO_WINDOW_MS = 10_000


class DecisionRejected(ValueError):
    """A stale manual choice or feed rule cannot be committed safely."""


@dataclass(frozen=True, slots=True)
class DecisionResult:
    """Idempotent outcome for one owner-authorized local decision."""

    episode_id: str
    action: str
    snapshot_digest: str
    queued: bool = False


@dataclass(frozen=True, slots=True)
class CompletionReservation:
    """The persisted Undo deadline holding one automatic capacity slot."""

    operation_id: str
    episode_id: str
    undo_deadline_ms: int
    state: str


def _now_ms(clock: Callable[[], datetime]) -> int:
    value = clock()
    if value.tzinfo is None or value.utcoffset() is None:
        raise DecisionRejected("naive_clock")
    return int(value.astimezone(timezone.utc).timestamp() * 1000)


def _snapshot_record(snapshot: dict, episode_id: str) -> dict:
    for record in snapshot["records"]:
        if record["kind"] == "episode" and record["id"] == episode_id:
            return record
    raise DecisionRejected("episode_missing")


def _replace_episode(store: SQLiteAuthorityStore, connection: sqlite3.Connection,
                     scope: dict, snapshot: dict, episode_id: str, **changes) -> dict:
    records = [json.loads(json.dumps(record)) for record in snapshot["records"]]
    record = next((item for item in records if item["kind"] == "episode" and item["id"] == episode_id), None)
    if record is None:
        raise DecisionRejected("episode_missing")
    record["episode"].update(changes)
    replacement = make_snapshot(scope, records)
    return store.replace_active_snapshot(connection, scope, snapshot["digest"], replacement)


def _receipt(connection: sqlite3.Connection, scope: dict, operation_id: str,
             episode_id: str, action: str) -> DecisionResult | None:
    row = connection.execute(
        "SELECT episode_id,action,result_json FROM feed_decision_receipts WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND operation_id=?",
        (*scope_key(scope), operation_id),
    ).fetchone()
    if row is None:
        return None
    if row["episode_id"] != episode_id or row["action"] != action:
        raise DecisionRejected("operation_conflict")
    value = json.loads(row["result_json"])
    return DecisionResult(value["episodeID"], value["action"], value["snapshotDigest"], value["queued"])


def _write_receipt(connection: sqlite3.Connection, scope: dict, operation_id: str,
                   result: DecisionResult, now_ms: int) -> None:
    connection.execute(
        "INSERT INTO feed_decision_receipts(owner_id,project_id,feed_id,epoch,operation_id,episode_id,action,result_json,created_at_ms) "
        "VALUES(?,?,?,?,?,?,?,?,?)",
        (*scope_key(scope), operation_id, result.episode_id, result.action,
         json_text({"episodeID": result.episode_id, "action": result.action,
                    "snapshotDigest": result.snapshot_digest, "queued": result.queued}), now_ms),
    )


def _intent_started(connection: sqlite3.Connection, scope: dict, episode_id: str,
                    intent_id: str) -> bool:
    lease = connection.execute(
        "SELECT 1 FROM feed_leases WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
        "AND episode_id=? AND intent_id=? AND attempt>0 LIMIT 1",
        (*scope_key(scope), episode_id, intent_id),
    ).fetchone()
    original = connection.execute(
        "SELECT 1 FROM feed_originals WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
        "AND episode_id=? AND intent_id=? LIMIT 1",
        (*scope_key(scope), episode_id, intent_id),
    ).fetchone()
    return lease is not None or original is not None


def _fence_episode_work(connection: sqlite3.Connection, scope: dict, episode_id: str,
                        now_ms: int) -> None:
    """Fence every unfinished intent before an explicit exclusion commits."""
    connection.execute(
        "UPDATE feed_leases SET status='fenced',updated_at_ms=? WHERE owner_id=? AND project_id=? "
        "AND feed_id=? AND epoch=? AND episode_id=? AND status IN ('leased','deferred')",
        (now_ms, *scope_key(scope), episode_id),
    )
    connection.execute(
        "UPDATE feed_intents SET state='superseded' WHERE owner_id=? AND project_id=? AND feed_id=? "
        "AND epoch=? AND episode_id=? AND state IN ('queued','leased','deferred','held_for_review')",
        (*scope_key(scope), episode_id),
    )


class FeedDecisions:
    """Local typed operation surface; no HTTP or user bearer route is exposed."""

    def __init__(self, *, store: SQLiteAuthorityStore, clock: Callable[[], datetime]) -> None:
        self._store = store
        self._clock = clock

    def current_policy_version(self, scope: dict) -> str:
        def read(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            return policy_version(connection, current_scope, snapshot)

        return self._store.with_active_scope_transaction(scope, read)

    def replace_rules(self, scope: dict, rules: Iterable[MatchRule], *,
                      expected_policy_version: str) -> str:
        """Persist rules and rebind only work that is safe under the new version."""
        checked = validate_rules(rules)
        now_ms = _now_ms(self._clock)
        serialized = [{"id": rule.rule_id, "field": rule.field,
                       "includePattern": rule.include_pattern,
                       "excludePattern": rule.exclude_pattern,
                       "action": rule.action, "enabled": rule.enabled}
                      for rule in checked]

        def update(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            old_version = policy_version(connection, current_scope, snapshot)
            if old_version != expected_policy_version:
                raise DecisionRejected("stale_policy")
            current_rules = [json.loads(row["rule_json"]) for row in connection.execute(
                "SELECT rule_json FROM feed_rules WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? ORDER BY ordinal",
                scope_key(current_scope),
            ).fetchall()]
            if current_rules == serialized:
                return old_version
            connection.execute("DELETE FROM feed_rules WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                               scope_key(current_scope))
            for ordinal, rule in enumerate(serialized):
                connection.execute(
                    "INSERT INTO feed_rules(owner_id,project_id,feed_id,epoch,ordinal,rule_json) VALUES(?,?,?,?,?,?)",
                    (*scope_key(current_scope), ordinal, json_text(rule)),
                )
            new_version = policy_version(connection, current_scope, snapshot)
            connection.execute("UPDATE feed_state SET policy_version=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                               (new_version, *scope_key(current_scope)))
            connection.execute("UPDATE feed_leases SET status='fenced',updated_at_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND status IN ('leased','deferred')",
                               (now_ms, *scope_key(current_scope)))
            intents = connection.execute(
                "SELECT i.*,c.decision,c.decision_source,c.eligibility,c.duplicate_state,c.lifecycle,c.prepared_revision_id "
                "FROM feed_intents i LEFT JOIN feed_catalog c USING(owner_id,project_id,feed_id,epoch,episode_id) "
                "WHERE i.owner_id=? AND i.project_id=? AND i.feed_id=? AND i.epoch=? "
                "AND i.state IN ('queued','leased','deferred','superseded')",
                scope_key(current_scope),
            ).fetchall()
            for intent in intents:
                deferred = (intent["state"] == "deferred" or intent["defer_until_ms"] is not None
                            or intent["defer_reason"] is not None or intent["deferral_count"] > 0
                            or intent["first_deferred_at_ms"] is not None)
                started = _intent_started(connection, current_scope, intent["episode_id"], intent["intent_id"])
                valid = (intent["eligibility"] == "eligible" and intent["decision"] != "skip"
                         and intent["duplicate_state"] != "same"
                         and intent["lifecycle"] not in {"retired", "completed", "cancelled"}
                         and intent["prepared_revision_id"] is None)
                manual_keep = intent["decision_source"] == "manual" and intent["decision"] == "keep"
                safely_queued_manual = (
                    intent["state"] in {"queued", "superseded"} and not started and not deferred and valid
                    and (intent["intent_kind"] == "manual"
                         or (manual_keep and intent["duplicate_state"] not in {"held", "same"}))
                )
                if safely_queued_manual:
                    connection.execute(
                        "UPDATE feed_intents SET policy_version=?,state='queued' WHERE owner_id=? AND project_id=? "
                        "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state IN ('queued','superseded')",
                        (new_version, *scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                    )
                    connection.execute(
                        "UPDATE feed_catalog SET policy_version=? WHERE owner_id=? AND project_id=? "
                        "AND feed_id=? AND epoch=? AND episode_id=?",
                        (new_version, *scope_key(current_scope), intent["episode_id"]),
                    )
                    continue

                if intent["intent_kind"] == "manual":
                    if not valid:
                        next_state = "superseded"
                    else:
                        next_state = "held_for_review"
                    connection.execute(
                        "UPDATE feed_intents SET state=? WHERE owner_id=? AND project_id=? AND feed_id=? "
                        "AND epoch=? AND episode_id=? AND intent_id=?",
                        (next_state, *scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                    )
                    if valid:
                        connection.execute(
                            "UPDATE feed_catalog SET lifecycle='held_for_review',policy_version=? WHERE owner_id=? "
                            "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                            (new_version, *scope_key(current_scope), intent["episode_id"]),
                        )
                elif manual_keep:
                    connection.execute(
                        "UPDATE feed_intents SET state='held_for_review' WHERE owner_id=? AND project_id=? "
                        "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                        (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                    )
                    connection.execute(
                        "UPDATE feed_catalog SET lifecycle='held_for_review',policy_version=? WHERE owner_id=? "
                        "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                        (new_version, *scope_key(current_scope), intent["episode_id"]),
                    )
                else:
                    connection.execute(
                        "UPDATE feed_intents SET state='superseded' WHERE owner_id=? AND project_id=? "
                        "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                        (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                    )
                    if started or deferred:
                        connection.execute(
                            "UPDATE feed_catalog SET lifecycle='held_for_review',policy_version=? WHERE owner_id=? "
                            "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                            (new_version, *scope_key(current_scope), intent["episode_id"]),
                        )
            connection.execute(
                "UPDATE feed_catalog SET lifecycle='held_for_review',policy_version=? WHERE owner_id=? "
                "AND project_id=? AND feed_id=? AND epoch=? AND eligibility='eligible' "
                "AND decision<>'skip' AND prepared_revision_id IS NULL "
                "AND lifecycle IN ('queued','waiting_space','present') "
                "AND EXISTS (SELECT 1 FROM feed_leases l WHERE l.owner_id=feed_catalog.owner_id "
                "AND l.project_id=feed_catalog.project_id AND l.feed_id=feed_catalog.feed_id "
                "AND l.epoch=feed_catalog.epoch AND l.episode_id=feed_catalog.episode_id AND l.attempt>0)",
                (new_version, *scope_key(current_scope)),
            )
            policy = next(row["policy"] for row in snapshot["records"] if row["kind"] == "policy")
            snapshot, _ = reapply_unstarted_automatic(
                self._store, connection, current_scope, snapshot, policy, new_version, now_ms)
            return new_version

        return self._store.with_active_scope_transaction(scope, update)

    def decide(self, scope: dict, *, episode_id: str, decision: str,
               operation_id: str) -> DecisionResult:
        """Save one explicit Keep or Skip choice; stale automation is fenced."""
        if decision not in {"keep", "skip"}:
            raise DecisionRejected("invalid_decision")
        self._validate_operation(operation_id)
        now_ms = _now_ms(self._clock)

        def commit(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            repeated = _receipt(connection, current_scope, operation_id, episode_id, decision)
            if repeated is not None:
                return repeated
            record = _snapshot_record(snapshot, episode_id)
            item = record["episode"]
            catalog = connection.execute(
                "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (*scope_key(current_scope), episode_id),
            ).fetchone()
            if catalog is None:
                raise DecisionRejected("feed_ledger_not_initialized")
            if decision == "keep" and (item["eligibility"] == "excluded" or item["decision"] == "skip"):
                raise DecisionRejected("explicit_reactivation_required")
            if decision == "skip":
                _fence_episode_work(connection, current_scope, episode_id, now_ms)
            eligibility = item["eligibility"] if decision == "keep" else "excluded"
            lifecycle = catalog["lifecycle"] if decision == "keep" else "retired"
            if decision == "keep" and lifecycle in {"waiting_space", "retired"}:
                lifecycle = "present"
            queued = False
            updated = _replace_episode(self._store, connection, current_scope, snapshot, episode_id,
                                       decision=decision, eligibility=eligibility)
            connection.execute(
                "UPDATE feed_catalog SET decision=?,eligibility=?,decision_source='manual',lifecycle=? "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (decision, eligibility, lifecycle, *scope_key(current_scope), episode_id),
            )
            if decision == "keep":
                prior_work = (catalog["intent_id"] is not None or connection.execute(
                    "SELECT 1 FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? LIMIT 1",
                    (*scope_key(current_scope), episode_id),
                ).fetchone() is not None or connection.execute(
                    "SELECT 1 FROM feed_leases WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? LIMIT 1",
                    (*scope_key(current_scope), episode_id),
                ).fetchone() is not None or connection.execute(
                    "SELECT 1 FROM feed_originals WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? LIMIT 1",
                    (*scope_key(current_scope), episode_id),
                ).fetchone() is not None)
                if catalog["intent_id"] is not None:
                    prior_intent = connection.execute(
                        "SELECT state FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? "
                        "AND epoch=? AND episode_id=? AND intent_id=?",
                        (*scope_key(current_scope), episode_id, catalog["intent_id"]),
                    ).fetchone()
                    queued = prior_intent is not None and prior_intent["state"] in {
                        "queued", "leased", "deferred", "held_for_review",
                    }
                baseline = connection.execute(
                    "SELECT 1 FROM feed_baseline WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                    (*scope_key(current_scope), episode_id),
                ).fetchone() is not None
                policy = next(value["policy"] for value in updated["records"] if value["kind"] == "policy")
                if (not prior_work and not baseline and item["duplicateState"] not in {"held", "same"}
                        and item.get("preparedRevisionID") is None and catalog["enclosure_url"]
                        and catalog["lifecycle"] != "held_for_review"
                        and policy["autoDownload"] and policy["autoPrepare"]):
                    version = policy_version(connection, current_scope, updated)
                    intent_id = enqueue_automatic(connection, current_scope, {
                        "episode_id": episode_id, "enclosure_url": catalog["enclosure_url"],
                        "byte_count": catalog["byte_count"], "fingerprint": catalog["fingerprint"],
                    }, version, now_ms)
                    connection.execute(
                        "UPDATE feed_catalog SET intent_id=?,lifecycle='queued',policy_version=? WHERE owner_id=? "
                        "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                        (intent_id, version, *scope_key(current_scope), episode_id),
                    )
                    lifecycle = "queued"
                    queued = True
            else:
                policy = next(value["policy"] for value in updated["records"] if value["kind"] == "policy")
                version = policy_version(connection, current_scope, updated)
                updated, _ = promote_waiting(self._store, connection, current_scope,
                                             updated, policy, version, now_ms)
            result = DecisionResult(episode_id, decision, updated["digest"], queued)
            _write_receipt(connection, current_scope, operation_id, result, now_ms)
            return result

        return self._store.with_active_scope_transaction(scope, commit)

    def resolve_duplicate(self, scope: dict, *, episode_id: str,
                          resolution: str, operation_id: str) -> DecisionResult:
        """Resolve only the newcomer row, preserving every earlier lookalike."""
        if resolution not in {"same", "different"}:
            raise DecisionRejected("invalid_duplicate_resolution")
        self._validate_operation(operation_id)
        now_ms = _now_ms(self._clock)

        def resolve(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            repeated = _receipt(connection, current_scope, operation_id, episode_id, resolution)
            if repeated is not None:
                return repeated
            record = _snapshot_record(snapshot, episode_id)
            item = record["episode"]
            if item["duplicateState"] != "held" or len(item["duplicateMembers"]) < 2:
                raise DecisionRejected("duplicate_not_held")
            catalog = connection.execute(
                "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (*scope_key(current_scope), episode_id),
            ).fetchone()
            if catalog is None:
                raise DecisionRejected("feed_ledger_not_initialized")
            if resolution == "same":
                decision, eligibility, lifecycle = "skip", "excluded", "retired"
            else:
                decision, eligibility, lifecycle = item["decision"], item["eligibility"], catalog["lifecycle"]
                if eligibility == "excluded":
                    raise DecisionRejected("tombstone_cannot_resurrect")
            queued = False
            decision_source = "manual" if resolution == "same" else catalog["decision_source"]
            new_duplicate_state = "same" if resolution == "same" else "different"
            baseline = connection.execute(
                "SELECT 1 FROM feed_baseline WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (*scope_key(current_scope), episode_id),
            ).fetchone() is not None
            manual_intent = connection.execute(
                "SELECT 1 FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? AND intent_kind='manual' LIMIT 1",
                (*scope_key(current_scope), episode_id),
            ).fetchone() is not None
            pending_intent = connection.execute(
                "SELECT 1 FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? AND state IN ('queued','leased','held_for_review') LIMIT 1",
                (*scope_key(current_scope), episode_id),
            ).fetchone() is not None
            if resolution == "different" and not baseline and decision_source != "manual" and decision != "skip":
                if manual_intent or pending_intent or item.get("preparedRevisionID") is not None:
                    # Explicit preparation and already queued work own this
                    # episode. Resolving its duplicate hold must not enqueue a
                    # second automatic attempt.
                    lifecycle = catalog["lifecycle"]
                else:
                    policy = next(value["policy"] for value in snapshot["records"] if value["kind"] == "policy")
                    rules = read_rules(connection, current_scope)
                    try:
                        action, _rule_id = evaluate_rules(rules, title=catalog["title"], notes=catalog["notes"])
                    except PolicyRejected:
                        lifecycle = "held_for_review"
                        action = "undecided"
                    if action == "skip":
                        decision, eligibility, lifecycle = "skip", "excluded", "retired"
                        decision_source = "automatic-rule"
                    elif policy["autoKeep"]:
                        version = policy_version(connection, current_scope, snapshot)
                        limit = policy.get("keptLimit")
                        used = active_capacity(connection, current_scope, now_ms)
                        has_capacity = limit is None or used < limit
                        if has_capacity:
                            decision = "keep"
                            decision_source = "automatic-rule" if action == "keep" else "automatic-policy"
                            lifecycle = "queued" if policy["autoDownload"] and policy["autoPrepare"] else "present"
                            if lifecycle == "queued" and catalog["enclosure_url"]:
                                intent_id = enqueue_automatic(connection, current_scope,
                                    {"episode_id": episode_id, "enclosure_url": catalog["enclosure_url"],
                                     "byte_count": catalog["byte_count"], "fingerprint": catalog["fingerprint"]},
                                    version, now_ms)
                                connection.execute("UPDATE feed_catalog SET intent_id=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                                                   (intent_id, *scope_key(current_scope), episode_id))
                                queued = True
                            elif lifecycle == "queued":
                                lifecycle = "held_for_review"
                        else:
                            decision, lifecycle = "undecided", "waiting_space"

            if resolution == "same":
                _fence_episode_work(connection, current_scope, episode_id, now_ms)
            updated = _replace_episode(self._store, connection, current_scope, snapshot, episode_id,
                                       decision=decision, eligibility=eligibility,
                                       duplicateState=new_duplicate_state)
            connection.execute(
                "UPDATE feed_catalog SET decision=?,eligibility=?,decision_source=?,duplicate_state=?,lifecycle=? "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (decision, eligibility, decision_source, new_duplicate_state, lifecycle,
                 *scope_key(current_scope), episode_id),
            )
            if resolution == "same":
                policy = next(value["policy"] for value in updated["records"] if value["kind"] == "policy")
                version = policy_version(connection, current_scope, updated)
                updated, _ = promote_waiting(self._store, connection, current_scope,
                                             updated, policy, version, now_ms)
            result = DecisionResult(episode_id, resolution, updated["digest"], queued)
            _write_receipt(connection, current_scope, operation_id, result, now_ms)
            return result

        return self._store.with_active_scope_transaction(scope, resolve)

    def prepare_manually(self, scope: dict, *, episode_id: str,
                         operation_id: str) -> DecisionResult:
        """Create one explicit worker intent, including for a held duplicate."""
        self._validate_operation(operation_id)
        now_ms = _now_ms(self._clock)

        def prepare(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            repeated = _receipt(connection, current_scope, operation_id, episode_id, "manual_prepare")
            if repeated is not None:
                return repeated
            item = _snapshot_record(snapshot, episode_id)["episode"]
            if item["eligibility"] != "eligible" or item["decision"] == "skip":
                raise DecisionRejected("episode_not_admitted")
            if item.get("duplicateState") == "same":
                raise DecisionRejected("tombstone_cannot_be_prepared")
            if item.get("preparedRevisionID") is not None:
                raise DecisionRejected("already_prepared")
            catalog = connection.execute("SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                                        (*scope_key(current_scope), episode_id)).fetchone()
            if catalog is None or not catalog["enclosure_url"]:
                raise DecisionRejected("source_unavailable")
            if catalog["lifecycle"] == "waiting_space":
                raise DecisionRejected("work_deferred_for_capacity")
            if catalog["lifecycle"] in {"retired", "completed", "cancelled"}:
                raise DecisionRejected("episode_not_admitted")

            intents = connection.execute(
                "SELECT * FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? ORDER BY CASE intent_kind WHEN 'manual' THEN 0 ELSE 1 END,created_at_ms,intent_id",
                (*scope_key(current_scope), episode_id),
            ).fetchall()
            for existing in intents:
                lease = connection.execute(
                    "SELECT status FROM feed_leases WHERE owner_id=? AND project_id=? AND feed_id=? "
                    "AND epoch=? AND episode_id=? AND intent_id=?",
                    (*scope_key(current_scope), episode_id, existing["intent_id"]),
                ).fetchone()
                if (existing["state"] in {"leased", "deferred", "held_for_review"}
                        or (lease is not None and lease["status"] in {"leased", "deferred"})
                        or existing["defer_until_ms"] is not None
                        or existing["defer_reason"] is not None
                        or existing["deferral_count"] > 0
                        or existing["first_deferred_at_ms"] is not None):
                    raise DecisionRejected("work_already_pending_or_deferred")
                if _intent_started(connection, current_scope, episode_id, existing["intent_id"]):
                    raise DecisionRejected("work_already_started")

            version = policy_version(connection, current_scope, snapshot)
            queued = [row for row in intents if row["state"] == "queued"]
            if queued:
                # Reuse unstarted work and make it manual so it can leave the
                # off-peak window without charging a second preparation.
                canonical = queued[0]
                for extra in queued[1:]:
                    connection.execute(
                        "UPDATE feed_intents SET state='superseded' WHERE owner_id=? AND project_id=? "
                        "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state='queued'",
                        (*scope_key(current_scope), episode_id, extra["intent_id"]),
                    )
                intent_id = canonical["intent_id"]
                connection.execute(
                    "UPDATE feed_intents SET intent_kind='manual',policy_version=? WHERE owner_id=? "
                    "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state='queued'",
                    (version, *scope_key(current_scope), episode_id, intent_id),
                )
            else:
                intent_id = "manual:" + operation_id
                connection.execute(
                    "INSERT INTO feed_intents(owner_id,project_id,feed_id,epoch,episode_id,intent_id,intent_kind,policy_version,state,source_url,source_byte_count,source_fingerprint,created_at_ms) "
                    "VALUES(?,?,?,?,?,?,'manual',?,'queued',?,?,?,?)",
                    (*scope_key(current_scope), episode_id, intent_id, version, catalog["enclosure_url"],
                     catalog["byte_count"], catalog["fingerprint"], now_ms),
                )
            connection.execute("UPDATE feed_catalog SET intent_id=?,lifecycle='queued' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                               (intent_id, *scope_key(current_scope), episode_id))
            result = DecisionResult(episode_id, "manual_prepare", snapshot["digest"], True)
            _write_receipt(connection, current_scope, operation_id, result, now_ms)
            return result

        return self._store.with_active_scope_transaction(scope, prepare)

    def reserve_manual_completion(self, scope: dict, *, episode_id: str,
                                  operation_id: str) -> CompletionReservation:
        """Commit completion and hold the freed automatic slot for exactly 10 seconds."""
        self._validate_operation(operation_id)
        now_ms = _now_ms(self._clock)

        def complete(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            state = connection.execute("SELECT logical_now_ms FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                                       scope_key(current_scope)).fetchone()
            if state is None:
                raise DecisionRejected("feed_ledger_not_initialized")
            logical = max(now_ms, state["logical_now_ms"])
            connection.execute("UPDATE feed_state SET logical_now_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                               (logical, *scope_key(current_scope)))
            existing = connection.execute("SELECT * FROM feed_capacity_reservations WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND operation_id=?",
                                          (*scope_key(current_scope), operation_id)).fetchone()
            if existing is not None:
                if existing["episode_id"] != episode_id:
                    raise DecisionRejected("operation_conflict")
                return CompletionReservation(operation_id, episode_id, existing["undo_deadline_ms"], existing["state"])
            item = _snapshot_record(snapshot, episode_id)["episode"]
            if item.get("preparedRevisionID") is None:
                raise DecisionRejected("episode_not_complete")
            if item["eligibility"] != "eligible" or item["decision"] != "keep":
                raise DecisionRejected("episode_not_currently_kept")
            catalog = connection.execute("SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                                         (*scope_key(current_scope), episode_id)).fetchone()
            if catalog is None:
                raise DecisionRejected("feed_ledger_not_initialized")
            deadline = logical + UNDO_WINDOW_MS
            connection.execute(
                "INSERT INTO feed_capacity_reservations(owner_id,project_id,feed_id,epoch,operation_id,episode_id,created_at_ms,undo_deadline_ms,state) "
                "VALUES(?,?,?,?,?,?,?,?, 'reserved')",
                (*scope_key(current_scope), operation_id, episode_id, logical, deadline),
            )
            self._fence_automatic(connection, current_scope, episode_id, now_ms)
            _replace_episode(self._store, connection, current_scope, snapshot, episode_id,
                             eligibility="excluded")
            connection.execute("UPDATE feed_catalog SET eligibility='excluded',lifecycle='completed' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                               (*scope_key(current_scope), episode_id))
            connection.execute("INSERT INTO feed_work_events(owner_id,project_id,feed_id,epoch,episode_id,intent_id,state,progress_units,progress_total,message,created_at_ms) VALUES(?,?,?,?,?,'','reserved',0,1,'waiting',?)",
                               (*scope_key(current_scope), episode_id, logical))
            return CompletionReservation(operation_id, episode_id, deadline, "reserved")

        return self._store.with_active_scope_transaction(scope, complete)

    def undo_manual_completion(self, scope: dict, *, episode_id: str,
                               operation_id: str) -> CompletionReservation:
        """Restore a completed row within its window, even above the lower cap."""
        self._validate_operation(operation_id)
        now_ms = _now_ms(self._clock)

        def undo(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            state = connection.execute("SELECT logical_now_ms FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                                       scope_key(current_scope)).fetchone()
            if state is None:
                raise DecisionRejected("feed_ledger_not_initialized")
            logical_now = max(now_ms, state["logical_now_ms"])
            connection.execute("UPDATE feed_state SET logical_now_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                               (logical_now, *scope_key(current_scope)))
            active_capacity(connection, current_scope, now_ms)
            row = connection.execute("SELECT * FROM feed_capacity_reservations WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND operation_id=?",
                                     (*scope_key(current_scope), operation_id)).fetchone()
            if row is None or row["episode_id"] != episode_id:
                raise DecisionRejected("unknown_completion")
            if row["state"] == "undone":
                return CompletionReservation(operation_id, episode_id, row["undo_deadline_ms"], "undone")
            if row["state"] != "reserved":
                return CompletionReservation(operation_id, episode_id, row["undo_deadline_ms"], "sealed")
            if logical_now >= row["undo_deadline_ms"]:
                connection.execute("UPDATE feed_capacity_reservations SET state='sealed' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND operation_id=? AND state='reserved'",
                                   (*scope_key(current_scope), operation_id))
                return CompletionReservation(operation_id, episode_id, row["undo_deadline_ms"], "sealed")
            updated = _replace_episode(self._store, connection, current_scope, snapshot, episode_id,
                                       eligibility="eligible", decision="keep")
            connection.execute("UPDATE feed_capacity_reservations SET state='undone' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND operation_id=? AND state='reserved'",
                               (*scope_key(current_scope), operation_id))
            connection.execute("UPDATE feed_catalog SET eligibility='eligible',decision='keep',decision_source='manual',lifecycle='ready' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                               (*scope_key(current_scope), episode_id))
            result = DecisionResult(episode_id, "undo_completion", updated["digest"])
            _write_receipt(connection, current_scope, operation_id + ":undo", result, now_ms)
            return CompletionReservation(operation_id, episode_id, row["undo_deadline_ms"], "undone")

        result = self._store.with_active_scope_transaction(scope, undo)
        if result.state == "sealed":
            raise DecisionRejected("undo_window_expired")
        return result

    def seal_completions(self, scope: dict) -> int:
        """Seal due Undo windows once and promote oldest waiting automatic rows."""
        now_ms = _now_ms(self._clock)

        def seal(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            ensure_schema(connection)
            policy = next(record["policy"] for record in snapshot["records"] if record["kind"] == "policy")
            version = policy_version(connection, current_scope, snapshot)
            prior = connection.execute("SELECT COUNT(*) AS count FROM feed_capacity_reservations WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND state='reserved'",
                                       scope_key(current_scope)).fetchone()["count"]
            updated_snapshot, promoted = promote_waiting(self._store, connection, current_scope,
                                                         snapshot, policy, version, now_ms)
            remaining = connection.execute("SELECT COUNT(*) AS count FROM feed_capacity_reservations WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND state='reserved'",
                                           scope_key(current_scope)).fetchone()["count"]
            if promoted:
                connection.execute("INSERT INTO feed_work_events(owner_id,project_id,feed_id,epoch,episode_id,intent_id,state,progress_units,progress_total,message,created_at_ms) VALUES(?,?,?,?,'','', 'queued',?,?,'queued',?)",
                                   (*scope_key(current_scope), promoted, max(promoted, 1), now_ms))
            return max(0, prior - remaining)

        return self._store.with_active_scope_transaction(scope, seal)

    def progress(self, scope: dict, *, episode_id: str | None = None):
        return self._store.with_active_scope_transaction(
            scope, lambda connection, current_scope, _snapshot:
            latest_progress(connection, current_scope, episode_id))

    @staticmethod
    def _fence_automatic(connection: sqlite3.Connection, scope: dict, episode_id: str, now_ms: int) -> None:
        connection.execute("UPDATE feed_leases SET status='fenced',updated_at_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND status='leased' AND intent_id IN (SELECT intent_id FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_kind='automatic')",
                           (now_ms, *scope_key(scope), episode_id, *scope_key(scope), episode_id))
        connection.execute("UPDATE feed_intents SET state='superseded' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_kind='automatic' AND state IN ('queued','leased')",
                           (*scope_key(scope), episode_id))

    @staticmethod
    def _validate_operation(operation_id: str) -> None:
        if (not isinstance(operation_id, str) or not operation_id or len(operation_id) > 128
                or any(ord(character) < 0x20 for character in operation_id)):
            raise DecisionRejected("invalid_operation_id")
