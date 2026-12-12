"""Pin an immutable generation-zero original before any rendering stage."""

from __future__ import annotations

import hashlib
import sqlite3
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import BinaryIO, Callable

from Server.authority_store import SQLiteAuthorityStore
from Server.leases import Lease, LeaseManager, LeaseRejected, _utc_milliseconds
from Server.objects import LocalSyntheticObjectStore, ObjectConflict
from Server.service_access import ServiceAccess, WorkerCapability
from Server.storage import ObjectVersion
from Server.store import ensure_schema, scope_key


class OriginalRejected(ValueError):
    """The selected source cannot be pinned or its winner is no longer present."""


@dataclass(frozen=True, slots=True)
class PinnedOriginal:
    """Verified generation-zero object selected for this item and intent."""

    version: ObjectVersion
    etag: str | None
    content_type: str


class _LeaseCheckedSink:
    """Stream asset bytes while periodically checking lease and cancellation."""

    def __init__(self, writer: BinaryIO, *, check: Callable[[], None], report: Callable[[int], None]) -> None:
        self._writer = writer
        self._check = check
        self._report = report
        self._since_check = 0
        self.count = 0

    def write(self, payload: bytes) -> int:
        self._since_check += len(payload)
        self.count += len(payload)
        if self._since_check >= 1024 * 1024:
            self._check()
            self._report(self.count)
            self._since_check = 0
        return self._writer.write(payload)


class OriginalManager:
    """Fetch and pin an original using the phase-one approved PublicFetcher."""

    def __init__(self, *, store: SQLiteAuthorityStore, objects: LocalSyntheticObjectStore,
                 fetcher, lease_manager: LeaseManager, service_access: ServiceAccess,
                 clock: Callable[[], datetime]) -> None:
        self._store = store
        self._objects = objects
        self._fetcher = fetcher
        self._leases = lease_manager
        self._access = service_access
        self._clock = clock

    def ensure_pinned(self, lease: Lease, capability: WorkerCapability) -> PinnedOriginal:
        """Return the persisted winner, fetching only if no winner exists."""
        self._access.require_worker(capability, scope=lease.scope)
        def read_pin(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, lease, capability, scope, snapshot, now_ms)
            ensure_schema(connection)
            row = connection.execute(
                "SELECT * FROM feed_originals WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(scope), lease.episode_id, lease.intent_id),
            ).fetchone()
            if row is not None:
                return self._version_from_row(row), row["etag"], row["content_type"]
            intent = connection.execute(
                "SELECT source_url,source_byte_count,source_fingerprint FROM feed_intents "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(scope), lease.episode_id, lease.intent_id),
            ).fetchone()
            if intent is None or not intent["source_url"] or intent["source_fingerprint"] is None:
                raise OriginalRejected("source_missing")
            return intent["source_url"], intent["source_byte_count"]

        current = self._store.with_active_scope_transaction(lease.scope, read_pin)
        if isinstance(current, tuple) and isinstance(current[0], ObjectVersion):
            return self._verify_persisted(lease, current[0], etag=current[1], content_type=current[2])
        object_key = self._object_key(lease)
        recovered = self._objects.recover_generation_zero(object_key)
        if recovered is not None:
            try:
                content_type = _canonical_audio_type("application/octet-stream", current[0])
            except ValueError:
                raise OriginalRejected("unsupported_audio_type") from None
            return self._persist_winner(lease, capability, recovered, etag=None,
                                        content_type=content_type)

        enclosure_url, expected_bytes = current
        stage_path = self._objects.create_stage()
        try:
            with stage_path.open("wb") as writer:
                sink = _LeaseCheckedSink(
                    writer,
                    check=lambda: self._assert_live(lease, capability),
                    report=lambda count: self._leases.record_progress(
                        lease, capability, completed=count,
                        total=max(count, expected_bytes or 250 * 1024 * 1024), message="fetching"),
                )
                try:
                    result = self._fetcher.fetch(
                        feed_id=lease.scope["feedID"], resource="asset", url=enclosure_url,
                        sink=sink, expected_bytes=expected_bytes,
                    )
                except Exception as error:
                    raise OriginalRejected("asset_fetch_failed") from error
                writer.flush()
            if result.body is not None or result.byte_count <= 0 or result.byte_count != sink.count:
                raise OriginalRejected("invalid_asset_result")
            try:
                winner_type = _canonical_audio_type(result.content_type, enclosure_url)
            except ValueError:
                raise OriginalRejected("unsupported_audio_type") from None
            self._assert_live(lease, capability)
            winner = self._objects.put_generation_zero(object_key, stage_path)
            if (winner.content_sha256 != result.content_sha256 or winner.byte_count != result.byte_count):
                # A prior generation-zero object won. Its hash is authoritative;
                # this attempt must recover it without another fetch or overwrite.
                recovered = self._objects.recover_generation_zero(object_key)
                if recovered is None:
                    raise OriginalRejected("original_race_unresolved")
                winner = recovered
                winner_etag = None
            else:
                winner_etag = result.etag
            return self._persist_winner(lease, capability, winner, etag=winner_etag,
                                        content_type=winner_type)
        finally:
            if stage_path.exists():
                stage_path.unlink()

    def _persist_winner(self, lease: Lease, capability: WorkerCapability,
                        version: ObjectVersion, *, etag: str | None,
                        content_type: str) -> PinnedOriginal:
        self._access.require_worker(capability, scope=lease.scope)
        def persist(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, lease, capability, scope, snapshot, now_ms)
            ensure_schema(connection)
            existing = connection.execute(
                "SELECT * FROM feed_originals WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(scope), lease.episode_id, lease.intent_id),
            ).fetchone()
            if existing is not None:
                pinned = self._version_from_row(existing)
                return pinned, existing["etag"], existing["content_type"]
            connection.execute(
                "INSERT INTO feed_originals(owner_id,project_id,feed_id,epoch,episode_id,intent_id,object_key,generation,content_hash,byte_count,etag,content_type) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                (*scope_key(scope), lease.episode_id, lease.intent_id, version.key, version.generation,
                 "sha256:" + version.content_sha256, version.byte_count, etag, content_type),
            )
            connection.execute(
                "UPDATE feed_leases SET original_key=?,original_generation=?,original_hash=?,original_length=?,updated_at_ms=? "
                "WHERE token=? AND attempt=? AND status='leased'",
                (version.key, version.generation, "sha256:" + version.content_sha256, version.byte_count,
                 now_ms, lease.token, lease.attempt),
            )
            return version, etag, content_type

        persisted, persisted_etag, persisted_content_type = self._store.with_active_scope_transaction(
            lease.scope, persist)
        return self._verify_persisted(lease, persisted, etag=persisted_etag,
                                      content_type=persisted_content_type)

    def _verify_persisted(self, lease: Lease, version: ObjectVersion,
                          *, etag: str | None = None,
                          content_type: str = "application/octet-stream") -> PinnedOriginal:
        if not self._objects.verify(version):
            raise OriginalRejected("pinned_original_lost_requires_explicit_action")
        return PinnedOriginal(version, etag, content_type)

    def _assert_live(self, lease: Lease, capability: WorkerCapability) -> None:
        self._access.require_worker(capability, scope=lease.scope)
        def check(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, lease, capability, scope, snapshot, now_ms)

        self._store.with_active_scope_transaction(lease.scope, check)

    @staticmethod
    def _object_key(lease: Lease) -> str:
        value = "\n".join((str(lease.scope["ownerID"]), str(lease.scope["projectID"]),
                           str(lease.scope["feedID"]), str(lease.scope["epoch"]),
                           lease.episode_id, lease.intent_id))
        return "original-" + hashlib.sha256(value.encode("utf-8")).hexdigest()

    @staticmethod
    def _version_from_row(row: sqlite3.Row) -> ObjectVersion:
        return ObjectVersion(row["object_key"], row["generation"],
                             row["content_hash"].removeprefix("sha256:"), row["byte_count"])


def _content_type_from_url(value: str) -> str:
    """Recover only a known audio type from the immutable registered URL."""
    from pathlib import PurePosixPath
    from urllib.parse import urlsplit

    suffix = PurePosixPath(urlsplit(value).path).suffix.lower()
    return {".mp3": "audio/mpeg", ".wav": "audio/wav", ".wave": "audio/wav"}.get(
        suffix, "application/octet-stream")


def _canonical_audio_type(value: str, enclosure_url: str) -> str:
    """Accept only the Linux MP3/WAV decoder set, with bounded MIME aliases."""
    reported = value.split(";", 1)[0].strip().lower()
    if reported in {"audio/mpeg", "audio/mp3"}:
        return "audio/mpeg"
    if reported in {"audio/wav", "audio/x-wav", "audio/vnd.wave"}:
        return "audio/wav"
    if reported == "application/octet-stream":
        inferred = _content_type_from_url(enclosure_url)
        if inferred in {"audio/mpeg", "audio/wav"}:
            return inferred
    raise ValueError("unsupported_audio_type")
