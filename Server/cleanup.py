"""Grace-period cleanup for unreferenced, cancelled prepared artifacts."""

from __future__ import annotations

import hashlib
import json
import re
import sqlite3
from dataclasses import dataclass
from typing import Any, Callable

from Server.authority_store import SQLiteAuthorityStore
from Server.identity import derive_podcast_revision
from Server.leases import Lease, LeaseManager, _utc_milliseconds
from Server.objects import LocalSyntheticObjectStore
from Server.service_access import ServiceAccess, WorkerCapability
from Server.storage import ObjectVersion
from Server.store import ensure_schema, scope_key


ABANDONED_CANDIDATE_GRACE_MS = 24 * 60 * 60 * 1000
MAX_CLEANUP_BATCH = 100
_HEX_64 = re.compile(r"[0-9a-f]{64}\Z")
_SOURCE_HASH = re.compile(r"sha256:[0-9a-f]{64}\Z")
_SCOPE_ID = re.compile(r"[A-Za-z0-9._:-]{1,512}\Z")
_REVISION_ID = re.compile(r"rev-[A-Za-z0-9._:-]{1,124}\Z")


def revision_object_key(scope: dict[str, object], revision_id: str) -> str:
    """Build the scope-bound immutable key used by render, publish, and cleanup."""
    fields = ("ownerID", "projectID", "feedID", "epoch")
    if (not isinstance(scope, dict) or any(key not in scope for key in fields)
            or any(type(scope[key]) is not str or _SCOPE_ID.fullmatch(scope[key]) is None
                   for key in fields[:3]) or type(scope["epoch"]) is not int
            or not 0 <= scope["epoch"] < 2**63 or not isinstance(revision_id, str)
            or _REVISION_ID.fullmatch(revision_id) is None):
        raise ValueError("invalid_revision_scope")
    binding = json.dumps(
        {key: scope[key] for key in fields}, sort_keys=True,
        separators=(",", ":"), ensure_ascii=False,
    ).encode("utf-8")
    scope_digest = hashlib.sha256(binding).hexdigest()[:24]
    return f"revision-{scope_digest}-{revision_id.removeprefix('rev-')}"


class CandidateRejected(ValueError):
    """Candidate metadata is stale, conflicting, or outside its lease fence."""


@dataclass(frozen=True, slots=True)
class CleanupReport:
    """Bounded cleanup counts without object keys or paths."""

    examined: int
    deleted: int
    skipped: int


class PreparedArtifactRegistry:
    """Durably register immutable output before and after object creation."""

    def __init__(self, *, store: SQLiteAuthorityStore, lease_manager: LeaseManager,
                 service_access: ServiceAccess, clock: Callable[[], Any]) -> None:
        self._store = store
        self._leases = lease_manager
        self._access = service_access
        self._clock = clock

    def reserve(self, lease: Lease, capability: WorkerCapability, *, revision_id: str,
                object_key: str, content_hash: str, byte_count: int,
                source_hash: str, pipeline_revision: str) -> None:
        """Persist an exact candidate identity before writing media bytes."""
        _validate_candidate(revision_id, object_key, content_hash, byte_count,
                            source_hash, pipeline_revision)
        try:
            expected_revision = derive_podcast_revision(lease.episode_id, "sha256:" + content_hash)
            expected_key = revision_object_key(lease.scope, expected_revision)
        except (TypeError, ValueError, UnicodeError):
            raise CandidateRejected("invalid_candidate_identity") from None
        if revision_id != expected_revision or object_key != expected_key:
            raise CandidateRejected("candidate_identity_mismatch")
        self._access.require_worker(capability, scope=lease.scope)

        def reserve_candidate(connection: sqlite3.Connection, scope: dict, snapshot: dict) -> None:
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, lease, capability, scope, snapshot, now_ms)
            ensure_schema(connection)
            identity = (*scope_key(scope), object_key)
            existing = connection.execute(
                "SELECT * FROM feed_revision_candidates WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND object_key=?", identity,
            ).fetchone()
            values = (lease.episode_id, lease.policy_version, revision_id, content_hash,
                      byte_count, source_hash, pipeline_revision)
            if existing is not None:
                if existing["state"] == "deleting":
                    raise CandidateRejected("candidate_cleanup_in_progress")
                old_values = (existing["episode_id"], existing["policy_version"], existing["revision_id"],
                              existing["content_hash"], existing["byte_count"], existing["source_hash"],
                              existing["pipeline_revision"])
                if old_values != values:
                    raise CandidateRejected("candidate_identity_conflict")
                if existing["intent_id"] != lease.intent_id:
                    old_intent = connection.execute(
                        "SELECT state FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? "
                        "AND epoch=? AND episode_id=? AND intent_id=?",
                        (*scope_key(scope), lease.episode_id, existing["intent_id"]),
                    ).fetchone()
                    if old_intent is None or old_intent["state"] != "cancelled":
                        raise CandidateRejected("candidate_in_use")
                    if self._artifact_referenced(connection, object_key, scope, lease.episode_id,
                                                 revision_id):
                        raise CandidateRejected("candidate_referenced")
                    connection.execute(
                        "UPDATE feed_revision_candidates SET intent_id=?,reserved_at_ms=? WHERE owner_id=? "
                        "AND project_id=? AND feed_id=? AND epoch=? AND object_key=? AND state<>'deleting'",
                        (lease.intent_id, now_ms, *identity),
                    )
                return
            connection.execute(
                "INSERT INTO feed_revision_candidates(owner_id,project_id,feed_id,epoch,episode_id,intent_id,"
                "policy_version,revision_id,object_key,generation,content_hash,byte_count,source_hash,"
                "pipeline_revision,state,reserved_at_ms,uploaded_at_ms) "
                "VALUES(?,?,?,?,?,?,?,?,?,NULL,?,?,?,?,'reserved',?,NULL)",
                (*scope_key(scope), lease.episode_id, lease.intent_id, lease.policy_version,
                 revision_id, object_key, content_hash, byte_count, source_hash, pipeline_revision, now_ms),
            )

        self._store.with_active_scope_transaction(lease.scope, reserve_candidate)

    def mark_uploaded(self, lease: Lease, capability: WorkerCapability, *,
                      version: ObjectVersion, revision_id: str, content_hash: str,
                      byte_count: int, source_hash: str, pipeline_revision: str) -> None:
        """Record verified generation-zero bytes after immutable creation."""
        if (not isinstance(version, ObjectVersion) or version.generation != 0
                or version.content_sha256 != content_hash or version.byte_count != byte_count):
            raise CandidateRejected("candidate_artifact_mismatch")
        self._access.require_worker(capability, scope=lease.scope)

        def mark(connection: sqlite3.Connection, scope: dict, snapshot: dict) -> None:
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, lease, capability, scope, snapshot, now_ms)
            ensure_schema(connection)
            updated = connection.execute(
                "UPDATE feed_revision_candidates SET generation=?,state='uploaded',uploaded_at_ms=? "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? "
                "AND policy_version=? AND revision_id=? AND object_key=? AND content_hash=? AND byte_count=? "
                "AND source_hash=? AND pipeline_revision=? AND state IN ('reserved','uploaded')",
                (version.generation, now_ms, *scope_key(scope), lease.episode_id, lease.intent_id,
                 lease.policy_version, revision_id, version.key, content_hash, byte_count,
                 source_hash, pipeline_revision),
            )
            if updated.rowcount != 1:
                raise CandidateRejected("candidate_reservation_missing")

        self._store.with_active_scope_transaction(lease.scope, mark)

    @staticmethod
    def verify_for_publication(connection: sqlite3.Connection, scope: dict,
                               lease: Lease, version: ObjectVersion, *, revision_id: str,
                               source_hash: str, pipeline_revision: str) -> None:
        """Require the registered upload to match the publishing transaction."""
        row = connection.execute(
            "SELECT * FROM feed_revision_candidates WHERE owner_id=? AND project_id=? AND feed_id=? "
            "AND epoch=? AND object_key=?",
            (*scope_key(scope), version.key),
        ).fetchone()
        if (row is None or row["state"] != "uploaded" or row["episode_id"] != lease.episode_id
                or row["intent_id"] != lease.intent_id or row["policy_version"] != lease.policy_version
                or row["revision_id"] != revision_id or row["generation"] != version.generation
                or row["content_hash"] != version.content_sha256 or row["byte_count"] != version.byte_count
                or row["source_hash"] != source_hash or row["pipeline_revision"] != pipeline_revision):
            raise CandidateRejected("candidate_publication_mismatch")

    @staticmethod
    def consume_for_publication(connection: sqlite3.Connection, scope: dict,
                                lease: Lease, version: ObjectVersion, *, revision_id: str,
                                source_hash: str, pipeline_revision: str) -> None:
        """Remove the candidate row in the same transaction that publishes it."""
        PreparedArtifactRegistry.verify_for_publication(
            connection, scope, lease, version, revision_id=revision_id,
            source_hash=source_hash, pipeline_revision=pipeline_revision,
        )
        deleted = connection.execute(
            "DELETE FROM feed_revision_candidates WHERE owner_id=? AND project_id=? AND feed_id=? "
            "AND epoch=? AND episode_id=? AND intent_id=? AND policy_version=? AND object_key=? "
            "AND state='uploaded' AND generation=? AND content_hash=? AND byte_count=?",
            (*scope_key(scope), lease.episode_id, lease.intent_id, lease.policy_version,
             version.key, version.generation, version.content_sha256, version.byte_count),
        )
        if deleted.rowcount != 1:
            raise CandidateRejected("candidate_publication_race")

    @staticmethod
    def _artifact_referenced(connection: sqlite3.Connection, object_key: str,
                             scope: dict, episode_id: str, revision_id: str) -> bool:
        return bool(
            connection.execute("SELECT 1 FROM feed_revisions WHERE object_key=? LIMIT 1",
                               (object_key,)).fetchone()
            or connection.execute("SELECT 1 FROM feed_originals WHERE object_key=? LIMIT 1",
                                  (object_key,)).fetchone()
            or connection.execute(
                "SELECT 1 FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? AND prepared_revision_id=? LIMIT 1",
                (*scope_key(scope), episode_id, revision_id),
            ).fetchone()
        )


class AbandonedArtifactCleaner:
    """Collect only aged, cancelled candidates in the private synthetic store."""

    def __init__(self, *, store: SQLiteAuthorityStore,
                 object_store: LocalSyntheticObjectStore,
                 service_access: ServiceAccess, clock: Callable[[], Any],
                 grace_ms: int = ABANDONED_CANDIDATE_GRACE_MS) -> None:
        if type(object_store) is not LocalSyntheticObjectStore:
            raise ValueError("synthetic_object_store_required")
        if type(grace_ms) is not int or grace_ms < ABANDONED_CANDIDATE_GRACE_MS:
            raise ValueError("cleanup_grace_below_minimum")
        self._store = store
        self._objects = object_store
        self._access = service_access
        self._clock = clock
        self._grace_ms = grace_ms

    def collect_abandoned(self, scope: dict[str, object], capability: WorkerCapability,
                          *, limit: int = MAX_CLEANUP_BATCH) -> CleanupReport:
        """Delete exact candidate generations only after current-reference checks."""
        if type(limit) is not int or not 1 <= limit <= MAX_CLEANUP_BATCH:
            raise ValueError("invalid_cleanup_limit")
        self._access.require_worker(capability, scope=scope)
        now_ms = _utc_milliseconds(self._clock())
        cutoff_ms = now_ms - self._grace_ms

        def collect(connection: sqlite3.Connection, current_scope: dict,
                    _snapshot: dict) -> CleanupReport:
            self._access.require_worker(capability, scope=current_scope)
            ensure_schema(connection)
            candidates = connection.execute(
                "SELECT c.* FROM feed_revision_candidates c JOIN feed_intents i USING(owner_id,project_id,feed_id,epoch,episode_id,intent_id) "
                "WHERE c.owner_id=? AND c.project_id=? AND c.feed_id=? AND c.epoch=? "
                "AND c.state IN ('reserved','uploaded') AND c.reserved_at_ms<=? AND i.state='cancelled' "
                "ORDER BY c.reserved_at_ms,c.object_key LIMIT ?",
                (*scope_key(current_scope), cutoff_ms, limit),
            ).fetchall()
            deleted = 0
            skipped = 0
            for candidate in candidates:
                try:
                    expected_revision = derive_podcast_revision(
                        candidate["episode_id"], "sha256:" + candidate["content_hash"])
                    expected_key = revision_object_key(current_scope, expected_revision)
                except (TypeError, ValueError, UnicodeError):
                    skipped += 1
                    continue
                if (candidate["revision_id"] != expected_revision
                        or candidate["object_key"] != expected_key):
                    skipped += 1
                    continue
                if self._has_live_reference(connection, current_scope, candidate):
                    skipped += 1
                    continue
                try:
                    version = self._objects.recover_generation_zero(candidate["object_key"])
                except (OSError, ValueError):
                    skipped += 1
                    continue
                if (version is None or version.content_sha256 != candidate["content_hash"]
                        or version.byte_count != candidate["byte_count"]
                        or candidate["generation"] not in {None, version.generation}):
                    skipped += 1
                    continue
                try:
                    self._access.require_worker(capability, scope=current_scope)
                    removed = self._objects.delete_generation_zero(version)
                except (OSError, ValueError):
                    removed = False
                if not removed:
                    skipped += 1
                    continue
                cursor = connection.execute(
                    "DELETE FROM feed_revision_candidates WHERE owner_id=? AND project_id=? AND feed_id=? "
                    "AND epoch=? AND object_key=? AND state IN ('reserved','uploaded') AND content_hash=? "
                    "AND byte_count=? AND reserved_at_ms<=?",
                    (*scope_key(current_scope), candidate["object_key"], candidate["content_hash"],
                     candidate["byte_count"], cutoff_ms),
                )
                if cursor.rowcount == 1:
                    deleted += 1
                else:
                    skipped += 1
            return CleanupReport(len(candidates), deleted, skipped)

        return self._store.with_active_scope_transaction(scope, collect)

    @staticmethod
    def _has_live_reference(connection: sqlite3.Connection, scope: dict,
                            candidate: sqlite3.Row) -> bool:
        key = candidate["object_key"]
        if (connection.execute("SELECT 1 FROM feed_revisions WHERE object_key=? LIMIT 1", (key,)).fetchone()
                or connection.execute("SELECT 1 FROM feed_originals WHERE object_key=? LIMIT 1", (key,)).fetchone()
                or connection.execute(
                    "SELECT 1 FROM feed_revision_candidates WHERE object_key=? AND NOT "
                    "(owner_id=? AND project_id=? AND feed_id=? AND epoch=?) LIMIT 1",
                    (key, *scope_key(scope)),
                ).fetchone()):
            return True
        intent = connection.execute(
            "SELECT state FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
            "AND episode_id=? AND intent_id=?",
            (*scope_key(scope), candidate["episode_id"], candidate["intent_id"]),
        ).fetchone()
        if intent is None or intent["state"] != "cancelled":
            return True
        lease = connection.execute(
            "SELECT status FROM feed_leases WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
            "AND episode_id=? AND intent_id=?",
            (*scope_key(scope), candidate["episode_id"], candidate["intent_id"]),
        ).fetchone()
        if lease is not None and lease["status"] in {"leased", "deferred"}:
            return True
        catalog = connection.execute(
            "SELECT prepared_revision_id FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? "
            "AND epoch=? AND episode_id=?",
            (*scope_key(scope), candidate["episode_id"]),
        ).fetchone()
        return catalog is None or catalog["prepared_revision_id"] == candidate["revision_id"]


def _validate_candidate(revision_id: str, object_key: str, content_hash: str, byte_count: int,
                        source_hash: str, pipeline_revision: str) -> None:
    if (not isinstance(revision_id, str) or not revision_id.startswith("rev-") or len(revision_id) > 128
            or not isinstance(object_key, str) or not object_key or len(object_key) > 1024
            or "\x00" in object_key or not isinstance(content_hash, str) or _HEX_64.fullmatch(content_hash) is None
            or type(byte_count) is not int or not 0 < byte_count <= 250 * 1024 * 1024
            or not isinstance(source_hash, str) or _SOURCE_HASH.fullmatch(source_hash) is None
            or not isinstance(pipeline_revision, str) or not pipeline_revision or len(pipeline_revision) > 128
            or any(ord(value) < 0x20 or ord(value) > 0x7E for value in pipeline_revision)):
        raise CandidateRejected("invalid_candidate_identity")
