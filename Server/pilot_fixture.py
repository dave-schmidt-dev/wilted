"""One-feed, local-first controls for the offline full-journey proof."""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Any, Callable
from pathlib import Path


class JourneyControlRejected(ValueError):
    """A private journey control was repeated or arrived out of order."""


class JourneyControls:
    """One-shot stdin controls fenced by the durable authority phase."""

    def __init__(self, store, local_scope: dict[str, Any], *,
                 prepare: Callable[[], dict[str, Any]],
                 verify_return: Callable[[], dict[str, Any]]) -> None:
        self._store = store
        self._local_scope = dict(local_scope)
        self._cloud_scope = dict(local_scope, epoch=local_scope["epoch"] + 1)
        self._returned_scope = dict(local_scope, epoch=local_scope["epoch"] + 2)
        self._prepare = prepare
        self._verify_return = verify_return
        self._state = "awaiting_activation"

    @property
    def state(self) -> str:
        return self._state

    def apply(self, value: Any) -> dict[str, Any]:
        """Apply exactly one control at each required owner transition."""
        if not isinstance(value, dict) or set(value) != {"control"} or not isinstance(value["control"], str):
            raise JourneyControlRejected("invalid_control")
        control = value["control"]
        if control == "advance_and_prepare":
            if self._state != "awaiting_activation":
                raise JourneyControlRejected("duplicate_or_out_of_order_control")
            self._require_authority(self._cloud_scope, "activeCloud")
            self._state = "preparing"
            try:
                result = self._prepare()
            except BaseException:
                # A failed callback may already have changed state; never replay it.
                self._state = "failed"
                raise
            self._state = "prepared"
            return {"accepted": True, "control": control, "evidence": result}
        if control == "complete_after_return":
            if self._state != "prepared":
                raise JourneyControlRejected("duplicate_or_out_of_order_control")
            self._require_authority(self._returned_scope, "local")
            self._state = "completing"
            try:
                result = self._verify_return()
            except BaseException:
                self._state = "failed"
                raise
            self._state = "complete"
            return {"accepted": True, "control": control, "evidence": result}
        raise JourneyControlRejected("unknown_control")

    def _require_authority(self, expected_scope: dict[str, Any], phase: str) -> None:
        with self._store._transaction() as connection:
            row = self._store._row(connection, expected_scope)
            if row is None or row["phase"] != phase or row["epoch"] != expected_scope["epoch"]:
                raise JourneyControlRejected("authority_phase_mismatch")


class JourneyClock:
    """Mutable UTC clock advanced only by the one-shot scheduler control."""

    def __init__(self) -> None:
        self.value = datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc)

    def __call__(self) -> datetime:
        return self.value

    def advance_for_poll(self) -> datetime:
        if self.value != datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc):
            raise JourneyControlRejected("clock_already_advanced")
        from datetime import timedelta

        self.value += timedelta(hours=2)
        return self.value


class OneFeedPilot:
    """Seed one empty Local scope and build its single synthetic public feed."""

    def __init__(self, root: Path, source: bytes) -> None:
        from Server.authority_store import SQLiteAuthorityStore
        from Server.fetch import FetchPolicy, PublicFetcher
        from Server.identity import derive_podcast_feed
        from Server.objects import LocalSyntheticObjectStore
        from Server.originals import OriginalManager
        from Server.tests import test_jobs
        from Server.tests.test_authority import fixture
        from Server.tests.test_jobs import FakeResolver, WorkerJobTests
        from Server.tests.test_lease import ASSETS, HORIZON
        from Server.leases import LeaseManager
        from types import SimpleNamespace

        self.root = root
        values = fixture()
        self.feed_url = "https://feeds.example.org/one.xml"
        self.local_scope = dict(values["snapshot"]["scope"],
                                feedID=derive_podcast_feed(self.feed_url), epoch=0)
        SQLiteAuthorityStore.create_synthetic_test_directory(root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(root)
        self.store.register_local_scope(self.local_scope)
        self.clock = JourneyClock()
        item = (
            '<item><guid>journey-episode</guid><title>Coastal science hour</title>'
            '<pubDate>Sat, 12 Dec 2026 13:00:00 GMT</pubDate>'
            f'<enclosure url="https://cdn.example.org/journey.mp3" length="{len(source)}"/>'
            '</item>'
        )
        self.feed_body = f"<rss><channel>{item}</channel></rss>".encode()
        self.transport = test_jobs.FakeTransport(self.feed_body)
        self.fetcher = PublicFetcher(
            policies={self.local_scope["feedID"]: FetchPolicy(
                frozenset({test_jobs.FEED_ORIGIN}), frozenset(ASSETS)
            )},
            resolver=FakeResolver(), transport=self.transport,
        )
        self.object_store = LocalSyntheticObjectStore(root / "job-objects")
        self.render_root = root / "rendered"
        self.render_root.mkdir(mode=0o700)
        self._worker_case = WorkerJobTests()
        self._worker_case.harness = SimpleNamespace(store=self.store, clock=self.clock)
        self._worker_case.root = root
        self._worker_case.object_store = self.object_store
        self._worker_case.render_root = self.render_root
        self._worker_case.transport = self.transport
        self._worker_case.fetcher = self.fetcher
        self._worker_case.feed_body = self.feed_body
        self._worker_case.feed = {"url": self.feed_url}
        self._worker_case.scope = self.local_scope
        self._worker_case.clock = self.clock
        self._worker_case.leases = None
        self._worker_case.originals = None
        self.source = source
        self._lease_manager_type = LeaseManager
        self._original_manager_type = OriginalManager
        self._horizon_ms = HORIZON

    def initialize_active_feed(self, scope: dict[str, Any]) -> tuple[dict, bool, str]:
        """Create the empty ledger from the just-activated consent snapshot."""
        from Server.poll import initialize_ledger

        return initialize_ledger(self.store, scope, self.feed_url, self.clock(),
                                 subscription_horizon_ms=self._horizon_ms)

    def worker_case(self, scope: dict[str, Any], access, capability):
        """Return WorkerJobTests helper methods with no LeaseTests setup side effects."""
        case = self._worker_case
        case.scope = scope
        case.feed = {"scope": scope, "url": self.feed_url, "access": access}
        case.access = access
        case.capability = capability
        case.leases = self._lease_manager_type(store=self.store, service_access=access, clock=self.clock)
        case.originals = self._original_manager_type(
            store=self.store, objects=self.object_store, fetcher=self.fetcher,
            lease_manager=case.leases, service_access=access, clock=self.clock,
        )
        return case

    def worker(self, scope: dict[str, Any], access, renderer, *, store=None):
        """Build the real worker without invoking WorkerJobTests.setUp."""
        from Server.jobs import WorkerService
        from Server.leases import LeaseManager
        from Server.originals import OriginalManager

        selected_store = store or self.store
        leases = LeaseManager(store=selected_store, service_access=access, clock=self.clock)
        originals = OriginalManager(
            store=selected_store, objects=self.object_store, fetcher=self.fetcher,
            lease_manager=leases, service_access=access, clock=self.clock,
        )
        return WorkerService(
            store=selected_store, object_store=self.object_store, local_objects=self.object_store,
            lease_manager=leases, originals=originals, service_access=access,
            renderer=renderer, clock=self.clock, allow_fixture_label_provider=True,
        )
