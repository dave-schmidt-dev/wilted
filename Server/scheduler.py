"""Authenticated hourly feed poller for one registered, active feed scope."""

from __future__ import annotations

import hashlib
import sqlite3
from dataclasses import dataclass
from datetime import datetime
from typing import Callable

from Server.authority_snapshot import validate_scope
from Server.authority_store import SQLiteAuthorityStore
from Server.feed_xml import FeedRejected, parse_feed
from Server.identity import derive_podcast_feed
from Server.poll import (PollApplyResult, apply_feed, content_key, initialize_ledger,
                         reuse_validated_feed, validation_key)
from Server.public_fetch import FetchRejected, parse_public_url
from Server.service_access import SchedulerCapability, ServiceAccess
from Server.store import ensure_schema, scope_key


@dataclass(frozen=True, slots=True)
class FeedRegistration:
    """Trusted 1.3 ingress result pinned to one owner/project/feed/epoch."""

    scope: dict[str, object]
    feed_url: str
    feed_origins: frozenset[str]
    asset_origins: frozenset[str]
    subscription_horizon_ms: int | None = None

    def __post_init__(self) -> None:
        scope = validate_scope(self.scope)
        if derive_podcast_feed(self.feed_url) != scope["feedID"]:
            raise ValueError("registered URL does not match the feed identity")
        parsed = parse_public_url(self.feed_url, allowed_origins=self.feed_origins)
        if parsed.url != self.feed_url:
            raise ValueError("registered feed URL must be canonical for public fetch")
        if not self.asset_origins:
            raise ValueError("at least one enclosure origin must be configured")
        if (self.subscription_horizon_ms is not None
                and (type(self.subscription_horizon_ms) is not int
                     or not 0 <= self.subscription_horizon_ms < 2**63)):
            raise ValueError("subscription horizon is invalid")


@dataclass(frozen=True, slots=True)
class PollOutcome:
    """Small poll result that contains no feed URL, item title or opaque ETag."""

    item_count: int
    admitted_count: int
    cursor_sequence: int
    changed: bool
    duplicate_etag: bool
    snapshot_digest: str


class FeedScheduler:
    """Poll exactly one registered feed through the approved PublicFetcher."""

    def __init__(self, *, store: SQLiteAuthorityStore, registration: FeedRegistration,
                 fetcher, service_access: ServiceAccess, clock: Callable[[], datetime]) -> None:
        self._store = store
        self._registration = registration
        self._fetcher = fetcher
        self._access = service_access
        self._clock = clock

    def poll_once(self, token: str) -> PollOutcome:
        """Verify a scheduler token, fetch one configured URL and apply its ETag once."""
        capability = self._access.authorize_poll(token)
        self._require_capability(capability)
        now = self._clock()
        state, _has_baseline, snapshot_digest = initialize_ledger(
            self._store, self._registration.scope, self._registration.feed_url, now,
            subscription_horizon_ms=self._registration.subscription_horizon_ms)
        self._record_progress("polling", now)
        try:
            fetched = self._fetcher.fetch(feed_id=self._registration.scope["feedID"],
                                          resource="feed", url=self._registration.feed_url)
        except Exception as error:
            self._record_progress("poll_failed", self._clock())
            raise FeedRejected("feed_fetch_failed") from error
        self._require_capability(capability)
        if fetched.body is None or len(fetched.body) != fetched.byte_count:
            self._record_progress("poll_failed", self._clock())
            raise FeedRejected("invalid_feed_response")
        body_sha256 = hashlib.sha256(fetched.body).hexdigest()
        body_key = content_key(body_sha256)
        checked_key = validation_key(
            body_sha256, feed_url=self._registration.feed_url,
            allowed_enclosure_origins=self._registration.asset_origins,
        )
        self._require_capability(capability)
        try:
            cached = reuse_validated_feed(
                self._store, self._registration.scope, body_key=body_key,
                checked_key=checked_key, expected_snapshot_digest=snapshot_digest,
                now=self._clock(), before_commit=lambda: self._require_capability(capability),
            )
        except Exception:
            self._record_progress("poll_failed", self._clock())
            raise
        if cached is not None:
            return PollOutcome(cached.item_count, cached.admitted_count, cached.cursor_sequence,
                               cached.changed, cached.duplicate_etag, cached.snapshot_digest)
        try:
            parsed = parse_feed(fetched.body, feed_url=self._registration.feed_url,
                                allowed_enclosure_origins=self._registration.asset_origins)
        except FeedRejected:
            self._record_progress("poll_failed", self._clock())
            raise
        self._require_capability(capability)
        try:
            applied = apply_feed(self._store, self._registration.scope, parsed=parsed, etag=body_key,
                                 now=self._clock(), expected_snapshot_digest=snapshot_digest,
                                 validation_key=checked_key,
                                 before_commit=lambda: self._require_capability(capability))
        except Exception:
            self._record_progress("poll_failed", self._clock())
            raise
        return PollOutcome(applied.item_count, applied.admitted_count, applied.cursor_sequence,
                           applied.changed, applied.duplicate_etag, applied.snapshot_digest)

    def _require_capability(self, capability: SchedulerCapability) -> None:
        self._access.require_scheduler(capability, scope=self._registration.scope)

    def _record_progress(self, message: str, now: datetime) -> None:
        now_ms = int(now.timestamp() * 1000)

        def record(connection: sqlite3.Connection, scope: dict, _snapshot: dict):
            ensure_schema(connection)
            connection.execute(
                "INSERT INTO feed_work_events(owner_id,project_id,feed_id,epoch,episode_id,intent_id,state,progress_units,progress_total,message,created_at_ms) "
                "VALUES(?,?,?,?,'','',?,0,1,?,?)",
                (*scope_key(scope), message, message, now_ms),
            )

        self._store.with_active_scope_transaction(self._registration.scope, record)
