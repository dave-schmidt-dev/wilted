"""Bounded, renewable single-worker leases fenced by the live authority."""

from __future__ import annotations

import json
import sqlite3
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Callable

from Server.authority_snapshot import SnapshotError
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.feed_policy import PolicyRejected, in_nightly_window
from Server.label_policy import MAX_DEFERRED_DELAYS
from Server.service_access import ServiceAccess, WorkerCapability
from Server.queue import promote_waiting
from Server.store import ensure_schema, policy_version, require_current_epoch, scope_key


MAX_ATTEMPTS = 4
MAX_LEASE_SECONDS = 5 * 60
MAX_TOTAL_SECONDS = 30 * 60
MAX_PROGRESS_TOTAL = 1_000_000_000
_DEFER_REASONS = frozenset({"provider-unavailable", "provider-rate-limited",
                            "provider-usage-limit", "daily-request-cap"})
_SAFE_PROGRESS = frozenset({"queued", "waiting", "fetching", "original_pinned", "rendering", "publishing",
                            "transcribed-samples", "prepared-bytes", "complete", "cancelled",
                            "retrying", "held_for_review"})


class LeaseRejected(ValueError):
    """A lease no longer owns current work or crossed a bounded retry fence."""


@dataclass(frozen=True, slots=True)
class Lease:
    """Single attempt fence returned only to the offline worker entry."""

    scope: dict[str, object]
    episode_id: str
    intent_id: str
    request_id: str
    token: str
    attempt: int
    policy_version: str
    expires_at_ms: int
    intent_kind: str


def _utc_milliseconds(value: datetime) -> int:
    if value.tzinfo is None or value.utcoffset() is None:
        raise LeaseRejected("naive_clock")
    return int(value.astimezone(timezone.utc).timestamp() * 1000)


def _episode(snapshot: dict, episode_id: str) -> dict:
    for record in snapshot["records"]:
        if record["kind"] == "episode" and record["id"] == episode_id:
            return record["episode"]
    raise LeaseRejected("episode_missing")


class LeaseManager:
    """Own durable queue claims; fixture-only authority claims stay separate."""

    def __init__(self, *, store: SQLiteAuthorityStore, service_access: ServiceAccess,
                 clock: Callable[[], datetime], max_attempts: int = MAX_ATTEMPTS,
                 lease_seconds: int = MAX_LEASE_SECONDS) -> None:
        if not 1 <= max_attempts <= MAX_ATTEMPTS or not 1 <= lease_seconds <= MAX_LEASE_SECONDS:
            raise ValueError("lease bounds exceed the reviewed limits")
        self._store = store
        self._access = service_access
        self._clock = clock
        self._max_attempts = max_attempts
        self._lease_seconds = lease_seconds

    def claim_next(self, scope: dict[str, object], capability: WorkerCapability,
                   *, request_id: str) -> Lease | None:
        """Claim the oldest ready item, recovering only claims past expiry."""
        self._access.require_worker(capability, scope=scope)
        if not isinstance(request_id, str) or not request_id or len(request_id) > 128:
            raise LeaseRejected("invalid_request_id")
        def claim(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
            self._access.require_worker(capability, scope=current_scope)
            now_ms = _utc_milliseconds(self._clock())
            ensure_schema(connection)
            require_current_epoch(connection, current_scope)
            state = connection.execute(
                "SELECT * FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                scope_key(current_scope),
            ).fetchone()
            if state is None or state["polling_stopped"]:
                return None
            policy = next(row["policy"] for row in snapshot["records"] if row["kind"] == "policy")
            version = policy_version(connection, current_scope, snapshot)
            connection.execute(
                "UPDATE feed_intents SET state='held_for_review',defer_until_ms=NULL,defer_reason=NULL "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND state='deferred' "
                "AND policy_version<>?",
                (*scope_key(current_scope), version),
            )
            connection.execute(
                "UPDATE feed_intents SET state='queued',defer_until_ms=NULL,defer_reason=NULL "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND state='deferred' "
                "AND policy_version=? AND defer_until_ms<=?",
                (*scope_key(current_scope), version, now_ms),
            )
            snapshot, _promoted = promote_waiting(
                self._store, connection, current_scope, snapshot, policy, version, now_ms)
            if state["policy_version"] != version:
                raise LeaseRejected("policy_version_changed")

            project_leases = connection.execute(
                "SELECT * FROM feed_leases WHERE owner_id=? AND project_id=? AND status='leased'",
                (current_scope["ownerID"], current_scope["projectID"]),
            ).fetchall()
            blocking_lease = None
            for old in project_leases:
                active_scope = self._store.is_current_active_scope_reference(
                    connection, owner_id=old["owner_id"], project_id=old["project_id"],
                    feed_id=old["feed_id"], producer_id=old["producer_id"], epoch=old["epoch"])
                if not active_scope or old["expires_at_ms"] <= now_ms:
                    if active_scope and self._scope_matches(old, current_scope):
                        active_ms = old["active_ms"] + max(
                            0, min(now_ms, old["expires_at_ms"]) - old["started_at_ms"])
                        exhausted = (old["attempt"] >= self._max_attempts
                                     or active_ms >= MAX_TOTAL_SECONDS * 1000)
                        next_state = "held_for_review" if exhausted else "queued"
                        connection.execute(
                            "UPDATE feed_leases SET status='expired',active_ms=?,updated_at_ms=? "
                            "WHERE token=? AND status='leased'",
                            (active_ms, now_ms, old["token"]))
                        connection.execute(
                            "UPDATE feed_intents SET state=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                            "AND episode_id=? AND intent_id=? AND state='leased'",
                            (next_state, *scope_key(current_scope), old["episode_id"], old["intent_id"]),
                        )
                        self._event(connection, current_scope, old["episode_id"], old["intent_id"], next_state, 0, 1,
                                    "retrying" if next_state == "queued" else "held_for_review", now_ms)
                    continue
                blocking_lease = old
                break
            spent = connection.execute(
                "SELECT * FROM feed_request_ids WHERE owner_id=? AND project_id=? AND request_id=?",
                (current_scope["ownerID"], current_scope["projectID"], request_id),
            ).fetchone()
            retry_target = None
            if spent is not None:
                if (spent["feed_id"] != current_scope["feedID"] or spent["epoch"] != current_scope["epoch"]):
                    return None
                spent_lease = connection.execute(
                    "SELECT * FROM feed_leases WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                    "AND episode_id=? AND intent_id=?",
                    (*scope_key(current_scope), spent["episode_id"], spent["intent_id"]),
                ).fetchone()
                if (spent_lease is not None and spent_lease["status"] == "leased"
                        and spent_lease["request_id"] == request_id):
                    intent = connection.execute(
                        "SELECT intent_kind FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                        (*scope_key(current_scope), spent["episode_id"], spent["intent_id"]),
                    ).fetchone()
                    return self._as_lease(current_scope, spent_lease,
                                          intent["intent_kind"] if intent else "automatic")
                intent = connection.execute(
                    "SELECT state FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                    (*scope_key(current_scope), spent["episode_id"], spent["intent_id"]),
                ).fetchone()
                if (spent_lease is None or spent_lease["status"] not in {"expired", "retrying", "deferred"}
                        or intent is None or intent["state"] != "queued"):
                    return None
                retry_target = spent["episode_id"], spent["intent_id"]
            if blocking_lease:
                prior = connection.execute(
                    "SELECT * FROM feed_leases WHERE request_id=? AND status='leased' AND owner_id=? AND project_id=?",
                    (request_id, current_scope["ownerID"], current_scope["projectID"]),
                ).fetchone()
                if prior is not None and self._scope_matches(prior, current_scope):
                    intent = connection.execute("SELECT intent_kind FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                                                (*scope_key(current_scope), prior["episode_id"], prior["intent_id"])).fetchone()
                    return self._as_lease(current_scope, prior, intent["intent_kind"] if intent else "automatic")
                return None

            query = (
                "SELECT i.*,c.published_ms,c.eligibility,c.decision,c.decision_source,c.duplicate_state,c.duplicate_members,c.lifecycle,c.prepared_revision_id "
                "FROM feed_intents i JOIN feed_catalog c USING(owner_id,project_id,feed_id,epoch,episode_id) "
                "WHERE i.owner_id=? AND i.project_id=? AND i.feed_id=? AND i.epoch=? AND i.state='queued' "
                "AND i.policy_version=?"
            )
            parameters = (*scope_key(current_scope), version)
            if retry_target is not None:
                query += " AND i.episode_id=? AND i.intent_id=?"
                parameters += retry_target
            query += " ORDER BY c.published_ms IS NULL,c.published_ms,c.episode_id"
            intents = connection.execute(query, parameters).fetchall()
            for intent in intents:
                if intent["prepared_revision_id"] is not None:
                    connection.execute(
                        "UPDATE feed_intents SET state='complete' WHERE owner_id=? AND project_id=? AND feed_id=? "
                        "AND epoch=? AND episode_id=? AND intent_id=? AND state='queued'",
                        (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                    )
                    continue
                if (intent["eligibility"] != "eligible"
                        or (intent["intent_kind"] != "manual" and intent["decision"] != "keep")
                        or intent["decision"] == "skip"
                        or intent["lifecycle"] in {"retired", "completed", "cancelled"}
                        or (intent["intent_kind"] != "manual" and intent["duplicate_state"] in {"held", "same"})):
                    connection.execute("UPDATE feed_intents SET state='held_for_review' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                                       (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]))
                    continue
                try:
                    allowed = intent["intent_kind"] == "manual" or (
                        policy["autoPrepare"] and in_nightly_window(
                            self._clock(), timezone_name=policy["timezone"],
                            start_minute=policy.get("offPeakStartMinute"), end_minute=policy.get("offPeakEndMinute")))
                except (PolicyRejected, ValueError):
                    connection.execute("UPDATE feed_intents SET state='held_for_review' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                                       (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]))
                    self._event(connection, current_scope, intent["episode_id"], intent["intent_id"],
                                "held_for_review", 0, 1, "held_for_review", now_ms)
                    continue
                if not allowed:
                    continue
                prior_lease = connection.execute(
                    "SELECT * FROM feed_leases WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                    "AND episode_id=? AND intent_id=?",
                    (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                ).fetchone()
                deferred_resume = prior_lease is not None and prior_lease["status"] == "deferred"
                attempt = (prior_lease["attempt"] if deferred_resume else
                           prior_lease["attempt"] + 1 if prior_lease is not None else 1)
                active_ms = prior_lease["active_ms"] if prior_lease is not None else 0
                active_remaining_ms = MAX_TOTAL_SECONDS * 1000 - active_ms
                if attempt > self._max_attempts or active_remaining_ms <= 0:
                    connection.execute("UPDATE feed_intents SET state='held_for_review' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                                       (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]))
                    continue
                token = uuid.uuid4().hex
                started_at = now_ms
                expires = min(now_ms + self._lease_seconds * 1000, now_ms + active_remaining_ms)
                if expires <= now_ms:
                    connection.execute("UPDATE feed_intents SET state='held_for_review' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                                       (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]))
                    continue
                if prior_lease is None:
                    connection.execute(
                        "INSERT INTO feed_leases(owner_id,project_id,feed_id,producer_id,epoch,episode_id,intent_id,token,request_id,attempt,status,expires_at_ms,policy_version,started_at_ms,updated_at_ms,execution_claimed) "
                        "VALUES(?,?,?,?,?,?,?,?,?,?, 'leased',?,?,?,?,0)",
                        (*scope_key(current_scope)[:3], current_scope["producerID"], current_scope["epoch"],
                         intent["episode_id"], intent["intent_id"], token, request_id, attempt, expires,
                         version, started_at, now_ms),
                    )
                elif prior_lease["status"] in {"expired", "retrying", "deferred"}:
                    connection.execute(
                        "UPDATE feed_leases SET token=?,request_id=?,attempt=?,status='leased',expires_at_ms=?,"
                        "policy_version=?,started_at_ms=?,updated_at_ms=?,execution_claimed=0 "
                        "WHERE owner_id=? AND project_id=? "
                        "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                        (token, request_id, attempt, expires, version, started_at, now_ms,
                         *scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                    )
                else:
                    connection.execute("UPDATE feed_intents SET state='held_for_review' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                                       (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]))
                    continue
                connection.execute(
                    "UPDATE feed_intents SET state='leased' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                    (*scope_key(current_scope), intent["episode_id"], intent["intent_id"]),
                )
                connection.execute(
                    "INSERT INTO feed_request_ids(owner_id,project_id,request_id,feed_id,epoch,episode_id,intent_id,created_at_ms) "
                    "VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(owner_id,project_id,request_id) DO NOTHING",
                    (current_scope["ownerID"], current_scope["projectID"], request_id,
                     current_scope["feedID"], current_scope["epoch"], intent["episode_id"],
                     intent["intent_id"], now_ms),
                )
                self._event(connection, current_scope, intent["episode_id"], intent["intent_id"],
                            "leased", 0, 1, "fetching", now_ms)
                return Lease(dict(current_scope), intent["episode_id"], intent["intent_id"], request_id,
                             token, attempt, version, expires, intent["intent_kind"])
            return None

        return self._store.with_active_scope_transaction(scope, claim)

    def begin_execution(self, lease: Lease, capability: WorkerCapability) -> bool:
        """Atomically allow exactly one runner to enter costly job stages."""
        self._access.require_worker(capability, scope=lease.scope)
        def begin(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            row = self._fenced_row(connection, lease, capability, scope, snapshot, now_ms)
            if row["execution_claimed"]:
                return False
            connection.execute("UPDATE feed_leases SET execution_claimed=1,updated_at_ms=? WHERE token=? AND attempt=? AND status='leased' AND execution_claimed=0",
                               (now_ms, lease.token, lease.attempt))
            return True

        return self._store.with_active_scope_transaction(lease.scope, begin)

    def renew(self, lease: Lease, capability: WorkerCapability) -> Lease:
        """Extend a live lease within both the short TTL and total task cap."""
        self._access.require_worker(capability, scope=lease.scope)
        def renew(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            row = self._fenced_row(connection, lease, capability, scope, snapshot, now_ms)
            cap_ms = row["started_at_ms"] + MAX_TOTAL_SECONDS * 1000 - row["active_ms"]
            expires = min(now_ms + self._lease_seconds * 1000, cap_ms)
            if expires <= now_ms:
                raise LeaseRejected("task_time_limit")
            connection.execute("UPDATE feed_leases SET expires_at_ms=?,updated_at_ms=? WHERE token=? AND attempt=? AND status='leased'",
                               (expires, now_ms, lease.token, lease.attempt))
            return Lease(lease.scope, lease.episode_id, lease.intent_id, lease.request_id,
                         lease.token, lease.attempt, lease.policy_version, expires, lease.intent_kind)

        return self._store.with_active_scope_transaction(lease.scope, renew)

    def record_progress(self, lease: Lease, capability: WorkerCapability, *, completed: int, total: int, message: str) -> None:
        """Persist bounded visible progress with a fixed non-sensitive label."""
        self._access.require_worker(capability, scope=lease.scope)
        if (type(completed) is not int or type(total) is not int or not 0 <= completed <= total
                or total < 1 or total > MAX_PROGRESS_TOTAL or message not in _SAFE_PROGRESS):
            raise LeaseRejected("invalid_progress")
        def progress(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._fenced_row(connection, lease, capability, scope, snapshot, now_ms)
            self._event(connection, scope, lease.episode_id, lease.intent_id,
                        "leased", completed, total, message, now_ms)

        self._store.with_active_scope_transaction(lease.scope, progress)

    def cancel(self, scope: dict[str, object], *, episode_id: str, intent_id: str) -> bool:
        """Fence one queued or in-flight intent and prevent automatic retry."""
        now_ms = _utc_milliseconds(self._clock())

        def cancel_intent(connection: sqlite3.Connection, current_scope: dict, _snapshot: dict):
            ensure_schema(connection)
            row = connection.execute(
                "SELECT state FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(current_scope), episode_id, intent_id),
            ).fetchone()
            if row is None or row["state"] in {"complete", "retired", "cancelled"}:
                return False
            connection.execute("UPDATE feed_intents SET state='cancelled' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                               (*scope_key(current_scope), episode_id, intent_id))
            connection.execute("UPDATE feed_leases SET status='cancelled',updated_at_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND status IN ('leased','deferred')",
                               (now_ms, *scope_key(current_scope), episode_id, intent_id))
            self._event(connection, current_scope, episode_id, intent_id, "cancelled", 0, 1, "cancelled", now_ms)
            return True

        return self._store.with_active_scope_transaction(scope, cancel_intent)

    def finish(self, lease: Lease, capability: WorkerCapability, *, outcome: str) -> None:
        """Release only a current, unexpired worker fence after its outcome."""
        self._access.require_worker(capability, scope=lease.scope)
        if outcome not in {"complete", "retrying", "cancelled", "held_for_review"}:
            raise LeaseRejected("invalid_outcome")
        def finish_lease(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            row = self._fenced_row(connection, lease, capability, scope, snapshot, now_ms)
            intent_state = {"complete": "complete", "retrying": "queued", "cancelled": "cancelled",
                            "held_for_review": "held_for_review"}[outcome]
            active_ms = row["active_ms"] + max(0, now_ms - row["started_at_ms"])
            connection.execute("UPDATE feed_leases SET status=?,active_ms=?,updated_at_ms=? WHERE token=? AND attempt=? AND status='leased'",
                               (outcome, active_ms, now_ms, lease.token, lease.attempt))
            connection.execute("UPDATE feed_intents SET state=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state='leased'",
                               (intent_state, *scope_key(scope), lease.episode_id, lease.intent_id))
            self._event(connection, scope, lease.episode_id, lease.intent_id, intent_state,
                        1 if outcome == "complete" else 0, 1, outcome, now_ms)

        self._store.with_active_scope_transaction(lease.scope, finish_lease)

    def defer(self, lease: Lease, capability: WorkerCapability, *, until: datetime,
              reason: str) -> None:
        """Release one lease into a durable no-sleep provider wait."""
        self._access.require_worker(capability, scope=lease.scope)
        if reason not in _DEFER_REASONS or until.tzinfo is None or until.utcoffset() is None:
            raise LeaseRejected("invalid_deferral")
        until_ms = _utc_milliseconds(until)

        def defer_intent(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._fenced_row(connection, lease, capability, scope, snapshot, now_ms)
            if until_ms <= now_ms:
                raise LeaseRejected("deferral_limit")
            row = connection.execute(
                "SELECT active_ms,started_at_ms FROM feed_leases WHERE token=? AND attempt=? AND status='leased'",
                (lease.token, lease.attempt),
            ).fetchone()
            if row is None:
                raise LeaseRejected("stale_lease")
            intent = connection.execute(
                "SELECT deferral_count,first_deferred_at_ms FROM feed_intents WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state='leased'",
                (*scope_key(scope), lease.episode_id, lease.intent_id),
            ).fetchone()
            if intent is None:
                raise LeaseRejected("intent_fenced")
            if intent["deferral_count"] >= MAX_DEFERRED_DELAYS:
                raise LeaseRejected("deferral_limit")
            first = (now_ms if intent["first_deferred_at_ms"] is None
                     else intent["first_deferred_at_ms"])
            count = intent["deferral_count"] + 1
            active_ms = row["active_ms"] + max(0, now_ms - row["started_at_ms"])
            connection.execute(
                "UPDATE feed_leases SET status='deferred',active_ms=?,updated_at_ms=? "
                "WHERE token=? AND attempt=? AND status='leased'",
                (active_ms, now_ms, lease.token, lease.attempt),
            )
            changed = connection.execute(
                "UPDATE feed_intents SET state='deferred',defer_until_ms=?,defer_reason=?,deferral_count=?,"
                "first_deferred_at_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? AND intent_id=? AND state='leased'",
                (until_ms, reason, count, first, *scope_key(scope), lease.episode_id, lease.intent_id),
            )
            if changed.rowcount != 1:
                raise LeaseRejected("intent_fenced")
            self._event(connection, scope, lease.episode_id, lease.intent_id, "deferred", 0, 1,
                        "waiting", now_ms)

        self._store.with_active_scope_transaction(lease.scope, defer_intent)

    def validate_fence(self, connection: sqlite3.Connection, lease: Lease,
                       capability: WorkerCapability,
                       scope: dict[str, object], snapshot: dict, now_ms: int):
        """Public internal fence for fetch, render and publication stages."""
        self._access.require_worker(capability, scope=scope)
        return self._fenced_row(connection, lease, capability, scope, snapshot, now_ms)

    def _fenced_row(self, connection: sqlite3.Connection, lease: Lease,
                    capability: WorkerCapability, scope: dict,
                    snapshot: dict, now_ms: int):
        ensure_schema(connection)
        self._access.require_worker(capability, scope=scope)
        now_ms = _utc_milliseconds(self._clock())
        if dict(scope) != dict(lease.scope) or now_ms >= lease.expires_at_ms:
            raise LeaseRejected("stale_lease")
        row = connection.execute("SELECT * FROM feed_leases WHERE token=?", (lease.token,)).fetchone()
        if (row is None or row["status"] != "leased" or row["attempt"] != lease.attempt
                or row["expires_at_ms"] <= now_ms or row["epoch"] != scope["epoch"]
                or row["owner_id"] != scope["ownerID"] or row["project_id"] != scope["projectID"]
                or row["feed_id"] != scope["feedID"] or row["producer_id"] != scope["producerID"]
                or row["episode_id"] != lease.episode_id or row["intent_id"] != lease.intent_id
                or row["policy_version"] != lease.policy_version):
            raise LeaseRejected("stale_lease")
        state = connection.execute("SELECT * FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                                   scope_key(scope)).fetchone()
        version = policy_version(connection, scope, snapshot)
        if state is None or state["polling_stopped"] or state["policy_version"] != version or version != lease.policy_version:
            raise LeaseRejected("policy_version_changed")
        item = _episode(snapshot, lease.episode_id)
        if (item["eligibility"] != "eligible"
                or (lease.intent_kind != "manual" and item["decision"] != "keep")
                or item["decision"] == "skip"
                or (lease.intent_kind != "manual" and item["duplicateState"] in {"held", "same"})
                or item.get("preparedRevisionID") is not None):
            raise LeaseRejected("episode_not_admitted")
        intent = connection.execute("SELECT state,policy_version,intent_kind FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                                    (*scope_key(scope), lease.episode_id, lease.intent_id)).fetchone()
        if (intent is None or intent["state"] != "leased" or intent["policy_version"] != lease.policy_version
                or intent["intent_kind"] != lease.intent_kind):
            raise LeaseRejected("intent_fenced")
        if row["original_key"] is not None:
            original = connection.execute(
                "SELECT object_key,generation,content_hash,byte_count FROM feed_originals "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(scope), lease.episode_id, lease.intent_id),
            ).fetchone()
            if (original is None or original["object_key"] != row["original_key"]
                    or original["generation"] != row["original_generation"]
                    or original["content_hash"] != row["original_hash"]
                    or original["byte_count"] != row["original_length"]):
                raise LeaseRejected("original_pin_changed")
        return row

    @staticmethod
    def _scope_matches(row: sqlite3.Row, scope: dict[str, object]) -> bool:
        return (row["owner_id"] == scope["ownerID"] and row["project_id"] == scope["projectID"]
                and row["feed_id"] == scope["feedID"] and row["epoch"] == scope["epoch"]
                and row["producer_id"] == scope["producerID"])

    @staticmethod
    def _as_lease(scope: dict, row: sqlite3.Row, intent_kind: str) -> Lease:
        return Lease(dict(scope), row["episode_id"], row["intent_id"], row["request_id"], row["token"],
                     row["attempt"], row["policy_version"], row["expires_at_ms"], intent_kind)

    @staticmethod
    def _event(connection: sqlite3.Connection, scope: dict, episode_id: str, intent_id: str,
               state: str, completed: int, total: int, message: str, now_ms: int) -> None:
        connection.execute(
            "INSERT INTO feed_work_events(owner_id,project_id,feed_id,epoch,episode_id,intent_id,state,progress_units,progress_total,message,created_at_ms) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?)",
            (*scope_key(scope), episode_id, intent_id, state, completed, total, message, now_ms),
        )
