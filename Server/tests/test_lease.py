"""Single-project lease recovery, request idempotency, and handback fencing."""

from __future__ import annotations

import copy
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

from Server.auth_fixture import SyntheticIssuer
from Server.authority import handle_request
from Server.authority_snapshot import make_snapshot
from Server.authority_store import SQLiteAuthorityStore
from Server.feed_xml import parse_feed
from Server.identity import derive_podcast_feed
from Server.leases import LeaseManager
from Server.poll import apply_feed, initialize_ledger
from Server.queue import latest_progress
from Server.service_access import SERVICE_AUDIENCE, ServiceAccess, ServiceIdentity
from Server.store import scope_key
from Server.tests.test_authority import fixture
from Server.tokens import SyntheticTokenVerifier


ASSETS = {"https://cdn.example.org"}
HORIZON = 1_577_836_800_000


class MutableClock:
    def __init__(self) -> None:
        self.value = datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc)

    def __call__(self) -> datetime:
        return self.value


class LeaseTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-authority-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-lease"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        self.clock = MutableClock()
        self.feeds = {
            "one": self._activate_feed("https://feeds.example.org/one.xml", "one", 2),
            "two": self._activate_feed("https://feeds.example.org/two.xml", "two", 2),
        }

    def tearDown(self) -> None:
        self.parent.cleanup()

    def _activate_feed(self, url: str, suffix: str, item_count: int):
        values = fixture()
        local = dict(values["snapshot"]["scope"], feedID=derive_podcast_feed(url))
        records = copy.deepcopy(values["snapshot"]["records"])
        policy = next(row["policy"] for row in records if row["kind"] == "policy")
        policy.update(autoDownload=True, autoKeep=True, autoPrepare=True,
                      offPeakStartMinute=0, offPeakEndMinute=1439)
        snapshot = make_snapshot(local, records)
        self.store.register_local_scope(local)
        transfer = "transfer-" + suffix
        journal = "journal-" + suffix
        begun = handle_request(self.store, {"protocolVersion": 1, "operation": "beginOptIn", "scope": local,
                                            "journalID": journal, "journalGeneration": 2,
                                            "transferID": transfer, "snapshot": snapshot})
        self.assertTrue(begun["accepted"], begun)
        activated = handle_request(self.store, {"protocolVersion": 1, "operation": "activateOptIn", "scope": local,
                                               "journalID": journal, "journalGeneration": 2,
                                               "transferID": transfer, "snapshotDigest": snapshot["digest"],
                                               "snapshotCount": snapshot["recordCount"]})
        self.assertTrue(activated["accepted"], activated)
        scope = activated["state"]["scope"]
        initialize_ledger(self.store, scope, url, self.clock(), subscription_horizon_ms=HORIZON)
        empty = parse_feed(b"<rss><channel/></rss>", feed_url=url, allowed_enclosure_origins=ASSETS)
        active_snapshot = self.store.with_active_scope_transaction(scope,
                                                                    lambda _c, _s, value: value)
        apply_feed(self.store, scope, parsed=empty, etag="baseline", now=self.clock(),
                   expected_snapshot_digest=active_snapshot["digest"])
        items = "".join(
            f'<item><guid>{suffix}-{index}</guid><title>{suffix} {index}</title>'
            f'<pubDate>Sat, 12 Dec 2026 13:{index:02d}:00 GMT</pubDate>'
            f'<enclosure url="https://cdn.example.org/{suffix}-{index}.mp3" length="10"/></item>'
            for index in range(item_count)
        )
        parsed = parse_feed(f"<rss><channel>{items}</channel></rss>".encode(),
                            feed_url=url, allowed_enclosure_origins=ASSETS)
        active_snapshot = self.store.with_active_scope_transaction(scope,
                                                                    lambda _c, _s, value: value)
        apply_feed(self.store, scope, parsed=parsed, etag="queued", now=self.clock(),
                   expected_snapshot_digest=active_snapshot["digest"])
        issuer = SyntheticIssuer()
        scheduler = ServiceIdentity("scheduler-" + suffix, "scheduler-service-" + suffix,
                                    scope["projectID"])
        worker = ServiceIdentity("worker-" + suffix, "worker-service-" + suffix,
                                 scope["projectID"])
        access = ServiceAccess(verifier=SyntheticTokenVerifier(issuer.public_key,
                                                               audience=SERVICE_AUDIENCE),
                               scheduler=scheduler, worker=worker, scope=scope,
                               clock=lambda: int(self.clock().timestamp()))
        token = issuer.issue(subject=worker.subject, project_id=worker.project_id,
                             principal=worker.principal, audience=SERVICE_AUDIENCE,
                             expires_at=int(self.clock().timestamp()) + 1800)
        return {"scope": scope, "url": url, "journal": journal, "transfer": transfer,
                "episodes": parsed.episodes, "access": access, "issuer": issuer, "worker": worker,
                "capability": access.authorize_worker(token),
                "manager": LeaseManager(store=self.store, service_access=access, clock=self.clock)}

    def test_expired_attempt_retries_same_intent_once_and_request_id_never_moves_items(self) -> None:
        feed = self.feeds["one"]
        manager, capability, scope = feed["manager"], feed["capability"], feed["scope"]
        first = manager.claim_next(scope, capability, request_id="job-x")
        self.assertIsNotNone(first)
        self.assertTrue(manager.begin_execution(first, capability))
        replay = manager.claim_next(scope, capability, request_id="job-x")
        self.assertEqual(replay.token, first.token)
        self.assertFalse(manager.begin_execution(replay, capability))
        self.clock.value = datetime.fromtimestamp(first.expires_at_ms / 1000, timezone.utc)
        retry = manager.claim_next(scope, capability, request_id="job-x")
        self.assertIsNotNone(retry)
        self.assertEqual(retry.episode_id, first.episode_id)
        self.assertEqual(retry.attempt, 2)
        self.assertNotEqual(retry.token, first.token)
        manager.finish(retry, capability, outcome="complete")
        self.assertIsNone(manager.claim_next(scope, capability, request_id="job-x"))
        next_job = manager.claim_next(scope, capability, request_id="job-y")
        self.assertIsNotNone(next_job)
        self.assertNotEqual(next_job.episode_id, first.episode_id)

    def test_stage_progress_preserves_sample_and_byte_counts(self) -> None:
        feed = self.feeds["one"]
        manager = feed["manager"]
        lease = manager.claim_next(feed["scope"], feed["capability"], request_id="progress-units")
        self.assertIsNotNone(lease)
        self.assertTrue(manager.begin_execution(lease, feed["capability"]))
        manager.record_progress(
            lease, feed["capability"], completed=560_000, total=691_200_000,
            message="transcribed-samples",
        )
        samples = self.store.with_active_scope_transaction(
            feed["scope"], lambda connection, scope, _snapshot:
                latest_progress(connection, scope, lease.episode_id),
        )
        self.assertEqual((samples.message, samples.completed, samples.total),
                         ("transcribed-samples", 560_000, 691_200_000))
        manager.record_progress(
            lease, feed["capability"], completed=4_194_304, total=250 * 1024 * 1024,
            message="prepared-bytes",
        )
        bytes_progress = self.store.with_active_scope_transaction(
            feed["scope"], lambda connection, scope, _snapshot:
                (connection.execute(
                    "SELECT message,progress_units,progress_total FROM feed_work_events WHERE owner_id=? "
                    "AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? ORDER BY event_id DESC LIMIT 1",
                    scope_key(scope) + (lease.episode_id,),
                ).fetchone()),
        )
        self.assertEqual((bytes_progress["message"], bytes_progress["progress_units"],
                          bytes_progress["progress_total"]),
                         ("prepared-bytes", 4_194_304, 250 * 1024 * 1024))

    def test_project_worker_slot_is_freed_on_expiry_and_fenced_handback(self) -> None:
        first_feed, second_feed = self.feeds["one"], self.feeds["two"]
        first_scope = first_feed["scope"]
        first_manager, first_capability = first_feed["manager"], first_feed["capability"]
        second_manager, second_capability = second_feed["manager"], second_feed["capability"]

        first = first_manager.claim_next(first_scope, first_capability, request_id="cross-feed-1")
        self.assertIsNotNone(first)
        self.assertIsNone(second_manager.claim_next(second_feed["scope"], second_capability,
                                                    request_id="cross-feed-2"))
        self.clock.value = datetime.fromtimestamp(first.expires_at_ms / 1000, timezone.utc)
        after_expiry = second_manager.claim_next(second_feed["scope"], second_capability,
                                                 request_id="cross-feed-3")
        self.assertIsNotNone(after_expiry)
        self.assertEqual(after_expiry.episode_id, second_feed["episodes"][0].episode_id)
        second_manager.cancel(second_feed["scope"], episode_id=after_expiry.episode_id,
                              intent_id=after_expiry.intent_id)

        next_first = first_manager.claim_next(first_scope, first_capability, request_id="cross-feed-4")
        self.assertIsNotNone(next_first)
        frozen = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginReturn", "scope": first_scope,
            "journalID": first_feed["journal"], "journalGeneration": 4,
            "transferID": first_feed["transfer"],
        })
        self.assertTrue(frozen["accepted"], frozen)
        available = second_manager.claim_next(second_feed["scope"], second_capability,
                                              request_id="cross-feed-after-return")
        self.assertIsNotNone(available)
        self.assertEqual(available.episode_id, second_feed["episodes"][1].episode_id)

    def test_five_provider_wait_windows_do_not_consume_worker_attempts_or_active_time(self) -> None:
        feed = self.feeds["one"]
        manager, capability, scope = feed["manager"], feed["capability"], feed["scope"]
        request_id = "provider-windows"
        attempt_number = None
        for minutes in (2, 5, 15, 30, 60):
            token = feed["issuer"].issue(
                subject=feed["worker"].subject, project_id=feed["worker"].project_id,
                principal=feed["worker"].principal, audience=SERVICE_AUDIENCE,
                expires_at=int(self.clock().timestamp()) + 1800,
            )
            capability = feed["access"].authorize_worker(token)
            lease = manager.claim_next(scope, capability, request_id=request_id)
            self.assertIsNotNone(lease, f"window {minutes} minutes")
            attempt_number = lease.attempt if attempt_number is None else attempt_number
            self.assertEqual(lease.attempt, attempt_number)
            self.assertTrue(manager.begin_execution(lease, capability))
            deadline = self.clock() + timedelta(minutes=minutes)
            manager.defer(lease, capability, until=deadline, reason="provider-unavailable")
            self.clock.value = deadline

        token = feed["issuer"].issue(
            subject=feed["worker"].subject, project_id=feed["worker"].project_id,
            principal=feed["worker"].principal, audience=SERVICE_AUDIENCE,
            expires_at=int(self.clock().timestamp()) + 1800,
        )
        capability = feed["access"].authorize_worker(token)
        resumed = manager.claim_next(scope, capability, request_id=request_id)
        self.assertIsNotNone(resumed)
        self.assertEqual(resumed.attempt, 1)
        self.assertTrue(manager.begin_execution(resumed, capability))
        manager.finish(resumed, capability, outcome="complete")
        active_ms = self.store.with_active_scope_transaction(
            scope, lambda connection, _scope, _snapshot: connection.execute(
                "SELECT active_ms FROM feed_leases WHERE token=?", (resumed.token,)
            ).fetchone()["active_ms"],
        )
        self.assertEqual(active_ms, 0)

    def test_active_time_accumulates_across_waits_but_wait_duration_is_excluded(self) -> None:
        feed = self.feeds["one"]
        manager, scope = feed["manager"], feed["scope"]

        def capability():
            token = feed["issuer"].issue(
                subject=feed["worker"].subject, project_id=feed["worker"].project_id,
                principal=feed["worker"].principal, audience=SERVICE_AUDIENCE,
                expires_at=int(self.clock().timestamp()) + 1800,
            )
            return feed["access"].authorize_worker(token)

        request_id = "active-time-windows"
        cumulative_active_minutes = 0
        for work_minutes, wait_minutes in ((4, 2), (4, 60)):
            cap = capability()
            lease = manager.claim_next(scope, cap, request_id=request_id)
            self.assertIsNotNone(lease)
            self.assertTrue(manager.begin_execution(lease, cap))
            self.clock.value += timedelta(minutes=work_minutes)
            deadline = self.clock() + timedelta(minutes=wait_minutes)
            manager.defer(lease, cap, until=deadline, reason="provider-unavailable")
            cumulative_active_minutes += work_minutes
            active_ms = self.store.with_active_scope_transaction(
                scope, lambda connection, _scope, _snapshot: connection.execute(
                    "SELECT active_ms FROM feed_leases WHERE token=?", (lease.token,)
                ).fetchone()["active_ms"],
            )
            self.assertEqual(active_ms, cumulative_active_minutes * 60 * 1000)
            self.clock.value = deadline

        cap = capability()
        resumed = manager.claim_next(scope, cap, request_id=request_id)
        self.assertIsNotNone(resumed)
        self.assertEqual(resumed.attempt, 1)
        self.assertEqual(resumed.expires_at_ms - int(self.clock().timestamp() * 1000), 5 * 60 * 1000)
        self.assertTrue(manager.begin_execution(resumed, cap))
        manager.finish(resumed, cap, outcome="complete")

    def test_claim_skips_already_prepared_catalog_rows(self) -> None:
        feed = self.feeds["one"]
        episode_id = feed["episodes"][0].episode_id
        self.store.with_active_scope_transaction(
            feed["scope"], lambda connection, _scope, _snapshot: connection.execute(
                "UPDATE feed_catalog SET prepared_revision_id='rev-already-ready',lifecycle='ready' "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (*scope_key(feed["scope"]), episode_id),
            ),
        )
        lease = feed["manager"].claim_next(
            feed["scope"], feed["capability"], request_id="skip-prepared",
        )
        self.assertIsNotNone(lease)
        self.assertNotEqual(lease.episode_id, episode_id)
        state = self.store.with_active_scope_transaction(
            feed["scope"], lambda connection, _scope, _snapshot: connection.execute(
                "SELECT state FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? AND intent_kind='automatic'",
                (*scope_key(feed["scope"]), episode_id),
            ).fetchone()["state"],
        )
        self.assertEqual(state, "complete")


if __name__ == "__main__":
    unittest.main(verbosity=2)
