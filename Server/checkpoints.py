"""Durable, lease-fenced pipeline checkpoints for recoverable local work."""

from __future__ import annotations

import hashlib
import json
import re
import secrets
import sqlite3
from dataclasses import dataclass
from datetime import datetime
from typing import Any

from Server.authority_store import SQLiteAuthorityStore
from Server.label_policy import MAX_DEFERRED_DELAYS
from Server.leases import Lease, LeaseManager, _utc_milliseconds
from Server.service_access import ServiceAccess, WorkerCapability
from Server.store import ensure_schema, scope_key


MAX_CHECKPOINT_BYTES = 8 * 1024 * 1024
_STAGES = frozenset({"speech", "labels", "label-policy", "render", "manifest"})
_STATES = frozenset({"accepted", "deferred", "started", "unknown"})
_REQUEST_DIGEST = re.compile(r"(?:sha256:)?[0-9a-f]{64}\Z")


class CheckpointRejected(ValueError):
    """A checkpoint is corrupt, stale, too large, or ambiguously delivered."""


@dataclass(frozen=True, slots=True)
class Checkpoint:
    stage: str
    key: str
    state: str
    payload: dict[str, Any]
    sha256: str


@dataclass(frozen=True, slots=True)
class ExternalRequest:
    """One in-memory capability for the external request that was just started."""

    holder_token: str
    request_digest: str


class StageCheckpoints:
    """Read/write only under the current worker fence and exact policy."""

    def __init__(self, *, store: SQLiteAuthorityStore, lease_manager: LeaseManager,
                 service_access: ServiceAccess, lease: Lease,
                 capability: WorkerCapability, clock: callable) -> None:
        self._store = store
        self._leases = lease_manager
        self._access = service_access
        self._lease = lease
        self._capability = capability
        self._clock = clock

    def update_lease(self, lease: Lease) -> None:
        """Follow a renewal while retaining the same token and attempt."""
        if (lease.token != self._lease.token or lease.attempt != self._lease.attempt
                or lease.scope != self._lease.scope):
            raise CheckpointRejected("checkpoint_lease_changed")
        self._lease = lease

    def read(self, stage: str, key: str) -> Checkpoint | None:
        _validate_name(stage, key)

        def load(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, _utc_milliseconds(self._clock()))
            ensure_schema(connection)
            row = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key),
            ).fetchone()
            if row is None:
                return None
            payload = _decode_payload(row["payload_json"], row["payload_sha256"])
            return Checkpoint(stage, key, row["state"], payload, row["payload_sha256"])

        return self._store.with_active_scope_transaction(self._lease.scope, load)

    def has_ambiguous_label_delivery(self) -> bool:
        """Check the intent-wide label stage before speech or policy bypasses."""
        def inspect(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, _utc_milliseconds(self._clock()))
            ensure_schema(connection)
            return connection.execute(
                "SELECT 1 FROM feed_checkpoints WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? AND intent_id=? AND stage='labels' AND state IN ('started','unknown') LIMIT 1",
                (*scope_key(scope), self._lease.episode_id, self._lease.intent_id),
            ).fetchone() is not None

        return self._store.with_active_scope_transaction(self._lease.scope, inspect)

    def find_label_checkpoint(self, key: str, *, request_digest: str) -> Checkpoint | None:
        """Find one intent-wide proof and reject label drift before a new request."""
        _validate_name("labels", key)
        _validate_request_digest(request_digest)

        def inspect(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, _utc_milliseconds(self._clock()))
            ensure_schema(connection)
            rows = connection.execute(
                "SELECT checkpoint_key,state,payload_json,payload_sha256 FROM feed_checkpoints "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? "
                "AND intent_id=? AND stage='labels' ORDER BY checkpoint_key",
                (*scope_key(scope), self._lease.episode_id, self._lease.intent_id),
            ).fetchall()
            if not rows:
                return None
            if len(rows) != 1:
                raise CheckpointRejected("label_identity_drift_requires_review")
            row = rows[0]
            payload = _decode_payload(row["payload_json"], row["payload_sha256"])
            if row["state"] in {"started", "unknown"}:
                raise CheckpointRejected("ambiguous_stage_requires_review")
            if payload.get("requestDigest") != request_digest:
                raise CheckpointRejected("label_identity_drift_requires_review")
            if row["state"] == "accepted":
                return Checkpoint("labels", row["checkpoint_key"], "accepted", payload,
                                  row["payload_sha256"])
            if row["state"] == "deferred" and row["checkpoint_key"] != key:
                raise CheckpointRejected("label_identity_drift_requires_review")
            if row["state"] != "deferred":
                raise CheckpointRejected("invalid_checkpoint_state")
            return Checkpoint("labels", key, "deferred", payload, row["payload_sha256"])

        return self._store.with_active_scope_transaction(self._lease.scope, inspect)

    def write(self, stage: str, key: str, payload: dict[str, Any], *, state: str = "accepted") -> Checkpoint:
        _validate_name(stage, key)
        if state not in {"accepted", "deferred"}:
            raise CheckpointRejected("invalid_checkpoint_state")
        encoded, digest = _encode_payload(payload)

        def save(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, now_ms)
            ensure_schema(connection)
            existing = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key),
            ).fetchone()
            if existing is not None:
                old_payload = _decode_payload(existing["payload_json"], existing["payload_sha256"])
                if existing["state"] == "accepted" and existing["payload_sha256"] == digest:
                    return Checkpoint(stage, key, "accepted", old_payload, digest)
                if existing["state"] in {"started", "unknown"}:
                    raise CheckpointRejected("ambiguous_stage_requires_review")
                if existing["payload_sha256"] != digest and existing["state"] != "deferred":
                    raise CheckpointRejected("checkpoint_conflict")
                connection.execute(
                    "UPDATE feed_checkpoints SET state=?,payload_json=?,payload_sha256=?,updated_at_ms=? WHERE owner_id=? "
                    "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                    (state, encoded, digest, now_ms, *scope_key(scope), self._lease.episode_id,
                     self._lease.intent_id, stage, key),
                )
            else:
                connection.execute(
                    "INSERT INTO feed_checkpoints(owner_id,project_id,feed_id,epoch,episode_id,intent_id,stage,checkpoint_key,state,payload_json,payload_sha256,updated_at_ms) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                    (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key,
                     state, encoded, digest, now_ms),
                )
            return Checkpoint(stage, key, state, payload, digest)

        return self._store.with_active_scope_transaction(self._lease.scope, save)

    def start_external(self, stage: str, key: str, *, request_digest: str) -> Checkpoint | ExternalRequest:
        """Atomically reserve one send and return its non-recoverable holder token."""
        _validate_name(stage, key)
        _validate_request_digest(request_digest)
        holder = secrets.token_urlsafe(32)
        holder_digest = hashlib.sha256(holder.encode("ascii")).hexdigest()
        payload = {"requestDigest": request_digest, "holderDigest": holder_digest}
        encoded, digest = _encode_payload(payload)

        def begin(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, now_ms)
            ensure_schema(connection)
            if stage == "labels":
                stage_rows = connection.execute(
                    "SELECT checkpoint_key,state,payload_json,payload_sha256 FROM feed_checkpoints "
                    "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? "
                    "AND intent_id=? AND stage='labels'",
                    (*scope_key(scope), self._lease.episode_id, self._lease.intent_id),
                ).fetchall()
                other_rows = [row for row in stage_rows if row["checkpoint_key"] != key]
                if other_rows:
                    if len(stage_rows) != 1:
                        raise CheckpointRejected("label_identity_drift_requires_review")
                    prior_row = other_rows[0]
                    prior_payload = _decode_payload(prior_row["payload_json"], prior_row["payload_sha256"])
                    if prior_row["state"] in {"started", "unknown"}:
                        raise CheckpointRejected("ambiguous_stage_requires_review")
                    if (prior_row["state"] == "accepted"
                            and prior_payload.get("requestDigest") == request_digest):
                        return Checkpoint("labels", prior_row["checkpoint_key"], "accepted",
                                          prior_payload, prior_row["payload_sha256"])
                    raise CheckpointRejected("label_identity_drift_requires_review")
            where = (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key)
            existing = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                where,
            ).fetchone()
            if existing is not None:
                prior = _decode_payload(existing["payload_json"], existing["payload_sha256"])
                if prior.get("requestDigest") != request_digest:
                    if stage == "labels":
                        if existing["state"] in {"started", "unknown"}:
                            raise CheckpointRejected("ambiguous_stage_requires_review")
                        raise CheckpointRejected("label_identity_drift_requires_review")
                    raise CheckpointRejected("checkpoint_conflict")
                if existing["state"] == "accepted":
                    return Checkpoint(stage, key, "accepted", prior, existing["payload_sha256"])
                if existing["state"] in {"started", "unknown"}:
                    raise CheckpointRejected("ambiguous_stage_requires_review")
                if existing["state"] != "deferred":
                    raise CheckpointRejected("invalid_checkpoint_state")
                updated = connection.execute(
                    "UPDATE feed_checkpoints SET state='started',payload_json=?,payload_sha256=?,updated_at_ms=? "
                    "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? "
                    "AND stage=? AND checkpoint_key=? AND state='deferred' AND payload_sha256=?",
                    (encoded, digest, now_ms, *where, existing["payload_sha256"]),
                )
                if updated.rowcount != 1:
                    raise CheckpointRejected("checkpoint_start_race")
            else:
                connection.execute(
                    "INSERT INTO feed_checkpoints(owner_id,project_id,feed_id,epoch,episode_id,intent_id,stage,checkpoint_key,state,payload_json,payload_sha256,updated_at_ms) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                    (*where, "started", encoded, digest, now_ms),
                )
            return ExternalRequest(holder, request_digest)

        return self._store.with_active_scope_transaction(self._lease.scope, begin)

    def require_external_send(self, stage: str, key: str, *, request_digest: str,
                              holder_token: str) -> None:
        """Recheck the current worker fence and exact started holder at send time.

        The reservation transaction and provider call cannot share a database
        lock. Revalidating immediately before the call closes the handback gap
        between reserving the one-shot holder and beginning local fixture I/O.
        """
        _validate_name(stage, key)
        _validate_request_digest(request_digest)
        if not isinstance(holder_token, str) or not 1 <= len(holder_token) <= 128:
            raise CheckpointRejected("invalid_request_holder")
        try:
            holder_digest = hashlib.sha256(holder_token.encode("ascii", errors="strict")).hexdigest()
        except UnicodeEncodeError as error:
            raise CheckpointRejected("invalid_request_holder") from error

        def validate(connection: sqlite3.Connection, scope: dict, snapshot: dict) -> None:
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, _utc_milliseconds(self._clock()))
            ensure_schema(connection)
            row = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? "
                "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? "
                "AND stage=? AND checkpoint_key=?",
                (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key),
            ).fetchone()
            if row is None:
                raise CheckpointRejected("request_holder_missing")
            payload = _decode_payload(row["payload_json"], row["payload_sha256"])
            if (row["state"] != "started" or payload.get("requestDigest") != request_digest
                    or payload.get("holderDigest") != holder_digest):
                raise CheckpointRejected("request_holder_mismatch")

        self._store.with_active_scope_transaction(self._lease.scope, validate)

    def accept_external(self, stage: str, key: str, *, request_digest: str,
                        holder_token: str, reply: dict[str, Any]) -> Checkpoint:
        """Accept a response only from the in-memory holder of the started request."""
        _validate_name(stage, key)
        _validate_request_digest(request_digest)
        if not isinstance(holder_token, str) or len(holder_token) > 128:
            raise CheckpointRejected("invalid_request_holder")
        try:
            holder_digest = hashlib.sha256(holder_token.encode("ascii", errors="strict")).hexdigest()
        except UnicodeEncodeError as error:
            raise CheckpointRejected("invalid_request_holder") from error
        payload = {"requestDigest": request_digest, "holderDigest": holder_digest, "reply": reply}
        encoded, digest = _encode_payload(payload)

        def accept(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, now_ms)
            ensure_schema(connection)
            where = (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key)
            existing = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                where,
            ).fetchone()
            if existing is None:
                raise CheckpointRejected("checkpoint_start_missing")
            prior = _decode_payload(existing["payload_json"], existing["payload_sha256"])
            if existing["state"] == "accepted":
                if prior == payload:
                    return Checkpoint(stage, key, "accepted", prior, existing["payload_sha256"])
                raise CheckpointRejected("checkpoint_conflict")
            if (existing["state"] != "started" or prior.get("requestDigest") != request_digest
                    or prior.get("holderDigest") != holder_digest):
                raise CheckpointRejected("request_holder_mismatch")
            changed = connection.execute(
                "UPDATE feed_checkpoints SET state='accepted',payload_json=?,payload_sha256=?,updated_at_ms=? "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? "
                "AND stage=? AND checkpoint_key=? AND state='started' AND payload_sha256=?",
                (encoded, digest, now_ms, *where, existing["payload_sha256"]),
            )
            if changed.rowcount != 1:
                raise CheckpointRejected("checkpoint_accept_race")
            return Checkpoint(stage, key, "accepted", payload, digest)

        return self._store.with_active_scope_transaction(self._lease.scope, accept)

    def mark_unknown(self, stage: str, key: str, *, request_digest: str,
                     holder_token: str) -> Checkpoint:
        """Record an ambiguous send only for the holder that began it."""
        _validate_name(stage, key)
        _validate_request_digest(request_digest)
        if not isinstance(holder_token, str) or len(holder_token) > 128:
            raise CheckpointRejected("invalid_request_holder")
        try:
            holder_digest = hashlib.sha256(holder_token.encode("ascii", errors="strict")).hexdigest()
        except UnicodeEncodeError as error:
            raise CheckpointRejected("invalid_request_holder") from error

        def mark(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, self._lease, self._capability,
                                        scope, snapshot, now_ms)
            ensure_schema(connection)
            where = (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key)
            existing = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                where,
            ).fetchone()
            if existing is None:
                raise CheckpointRejected("checkpoint_start_missing")
            payload = _decode_payload(existing["payload_json"], existing["payload_sha256"])
            if (existing["state"] != "started" or payload.get("requestDigest") != request_digest
                    or payload.get("holderDigest") != holder_digest):
                raise CheckpointRejected("request_holder_mismatch")
            changed = connection.execute(
                "UPDATE feed_checkpoints SET state='unknown',updated_at_ms=? WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=? "
                "AND state='started' AND payload_sha256=?",
                (now_ms, *where, existing["payload_sha256"]),
            )
            if changed.rowcount != 1:
                raise CheckpointRejected("checkpoint_unknown_race")
            return Checkpoint(stage, key, "unknown", payload, existing["payload_sha256"])

        return self._store.with_active_scope_transaction(self._lease.scope, mark)

    def defer_external(self, stage: str, key: str, *, request_digest: str,
                       holder_token: str, until: datetime, reason: str) -> Checkpoint:
        """Atomically persist a no-send reply and its durable queue wait."""
        _validate_name(stage, key)
        _validate_request_digest(request_digest)
        if not isinstance(holder_token, str) or len(holder_token) > 128:
            raise CheckpointRejected("invalid_request_holder")
        try:
            holder_digest = hashlib.sha256(holder_token.encode("ascii", errors="strict")).hexdigest()
        except UnicodeEncodeError as error:
            raise CheckpointRejected("invalid_request_holder") from error
        until_ms = _utc_milliseconds(until)

        def defer(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._persist_deferred_work(connection, scope, snapshot, now_ms=now_ms,
                                        until_ms=until_ms, reason=reason)
            ensure_schema(connection)
            where = (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key)
            existing = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                where,
            ).fetchone()
            if existing is None:
                raise CheckpointRejected("checkpoint_start_missing")
            prior = _decode_payload(existing["payload_json"], existing["payload_sha256"])
            if (existing["state"] != "started" or prior.get("requestDigest") != request_digest
                    or prior.get("holderDigest") != holder_digest):
                raise CheckpointRejected("request_holder_mismatch")
            intent = connection.execute(
                "SELECT deferral_count,first_deferred_at_ms FROM feed_intents WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(scope), self._lease.episode_id, self._lease.intent_id),
            ).fetchone()
            payload = {
                "requestDigest": request_digest, "holderDigest": holder_digest,
                "deferral": {"reason": reason, "waitUntilMilliseconds": until_ms,
                             "deferralCount": intent["deferral_count"],
                             "firstDeferredAtMilliseconds": intent["first_deferred_at_ms"]},
                "reply": {"status": "not_sent", "reason": reason},
            }
            encoded, digest = _encode_payload(payload)
            changed = connection.execute(
                "UPDATE feed_checkpoints SET state='deferred',payload_json=?,payload_sha256=?,updated_at_ms=? "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? "
                "AND stage=? AND checkpoint_key=? AND state='started' AND payload_sha256=?",
                (encoded, digest, now_ms, *where, existing["payload_sha256"]),
            )
            if changed.rowcount != 1:
                raise CheckpointRejected("checkpoint_defer_race")
            return Checkpoint(stage, key, "deferred", payload, digest)

        return self._store.with_active_scope_transaction(self._lease.scope, defer)

    def defer_without_external(self, stage: str, key: str, *, request_digest: str,
                               until: datetime, reason: str) -> Checkpoint:
        """Atomically persist a local policy wait without reserving a send."""
        _validate_name(stage, key)
        _validate_request_digest(request_digest)
        until_ms = _utc_milliseconds(until)

        def defer(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._persist_deferred_work(connection, scope, snapshot, now_ms=now_ms,
                                        until_ms=until_ms, reason=reason)
            ensure_schema(connection)
            where = (*scope_key(scope), self._lease.episode_id, self._lease.intent_id, stage, key)
            existing = connection.execute(
                "SELECT state,payload_json,payload_sha256 FROM feed_checkpoints WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND stage=? AND checkpoint_key=?",
                where,
            ).fetchone()
            intent = connection.execute(
                "SELECT deferral_count,first_deferred_at_ms FROM feed_intents WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(scope), self._lease.episode_id, self._lease.intent_id),
            ).fetchone()
            payload = {"requestDigest": request_digest,
                       "deferral": {"reason": reason, "waitUntilMilliseconds": until_ms,
                                    "deferralCount": intent["deferral_count"],
                                    "firstDeferredAtMilliseconds": intent["first_deferred_at_ms"]}}
            encoded, payload_digest = _encode_payload(payload)
            if existing is not None:
                old = _decode_payload(existing["payload_json"], existing["payload_sha256"])
                if (existing["state"] in {"started", "unknown"}
                        or old.get("requestDigest") != request_digest):
                    raise CheckpointRejected("ambiguous_stage_requires_review")
                connection.execute(
                    "UPDATE feed_checkpoints SET state='deferred',payload_json=?,payload_sha256=?,updated_at_ms=? "
                    "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? "
                    "AND stage=? AND checkpoint_key=?",
                    (encoded, payload_digest, now_ms, *where),
                )
            else:
                connection.execute(
                    "INSERT INTO feed_checkpoints(owner_id,project_id,feed_id,epoch,episode_id,intent_id,stage,checkpoint_key,state,payload_json,payload_sha256,updated_at_ms) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                    (*where, "deferred", encoded, payload_digest, now_ms),
                )
            return Checkpoint(stage, key, "deferred", payload, payload_digest)

        return self._store.with_active_scope_transaction(self._lease.scope, defer)

    def _persist_deferred_work(self, connection: sqlite3.Connection, scope: dict,
                               snapshot: dict, *, now_ms: int, until_ms: int,
                               reason: str) -> None:
        from Server.leases import _DEFER_REASONS

        row = self._leases.validate_fence(connection, self._lease, self._capability,
                                          scope, snapshot, now_ms)
        if until_ms <= now_ms or reason not in _DEFER_REASONS:
            raise CheckpointRejected("invalid_checkpoint_deferral")
        intent = connection.execute(
            "SELECT deferral_count,first_deferred_at_ms FROM feed_intents WHERE owner_id=? AND project_id=? "
            "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state='leased'",
            (*scope_key(scope), self._lease.episode_id, self._lease.intent_id),
        ).fetchone()
        if intent is None or intent["deferral_count"] >= MAX_DEFERRED_DELAYS:
            raise CheckpointRejected("deferral_limit")
        first = (now_ms if intent["first_deferred_at_ms"] is None
                 else intent["first_deferred_at_ms"])
        count = intent["deferral_count"] + 1
        active_ms = row["active_ms"] + max(0, now_ms - row["started_at_ms"])
        changed = connection.execute(
            "UPDATE feed_leases SET status='deferred',active_ms=?,updated_at_ms=? "
            "WHERE token=? AND attempt=? AND status='leased'",
            (active_ms, now_ms, self._lease.token, self._lease.attempt),
        )
        if changed.rowcount != 1:
            raise CheckpointRejected("deferred_lease_race")
        changed = connection.execute(
            "UPDATE feed_intents SET state='deferred',defer_until_ms=?,defer_reason=?,deferral_count=?,"
            "first_deferred_at_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
            "AND episode_id=? AND intent_id=? AND state='leased'",
            (until_ms, reason, count, first, *scope_key(scope),
             self._lease.episode_id, self._lease.intent_id),
        )
        if changed.rowcount != 1:
            raise CheckpointRejected("deferred_intent_race")
        self._leases._event(connection, scope, self._lease.episode_id, self._lease.intent_id,
                            "deferred", 0, 1, "waiting", now_ms)


def _validate_name(stage: str, key: str) -> None:
    if (stage not in _STAGES or not isinstance(key, str) or not key or len(key) > 256
            or any(ord(character) < 0x21 or ord(character) > 0x7e for character in key)):
        raise CheckpointRejected("invalid_checkpoint_key")


def _validate_request_digest(value: object) -> None:
    if not isinstance(value, str) or _REQUEST_DIGEST.fullmatch(value) is None:
        raise CheckpointRejected("invalid_request_digest")


def _encode_payload(payload: dict[str, Any]) -> tuple[str, str]:
    if not isinstance(payload, dict):
        raise CheckpointRejected("invalid_checkpoint_payload")
    try:
        encoded = json.dumps(payload, sort_keys=True, separators=(",", ":"),
                             ensure_ascii=False, allow_nan=False)
        raw = encoded.encode("utf-8")
    except (TypeError, ValueError, UnicodeEncodeError, RecursionError) as error:
        raise CheckpointRejected("invalid_checkpoint_payload") from error
    if len(raw) > MAX_CHECKPOINT_BYTES:
        raise CheckpointRejected("checkpoint_size_limit")
    return encoded, hashlib.sha256(raw).hexdigest()


def _decode_payload(encoded: str, expected_hash: str) -> dict[str, Any]:
    raw = encoded.encode("utf-8")
    if len(raw) > MAX_CHECKPOINT_BYTES or hashlib.sha256(raw).hexdigest() != expected_hash:
        raise CheckpointRejected("checkpoint_corrupt")
    try:
        payload = json.loads(encoded)
    except (ValueError, RecursionError) as error:
        raise CheckpointRejected("checkpoint_corrupt") from error
    if not isinstance(payload, dict):
        raise CheckpointRejected("checkpoint_corrupt")
    return payload
