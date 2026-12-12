"""Atomic feed-rule reapplication and completion-window regressions."""

from __future__ import annotations

import copy
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from Server.auth_fixture import SyntheticIssuer
from Server.authority import handle_request
from Server.authority_snapshot import make_snapshot
from Server.authority_store import SQLiteAuthorityStore
from Server.decisions import DecisionRejected, FeedDecisions
from Server.feed_xml import parse_feed
from Server.feed_policy import MatchRule
from Server.identity import derive_podcast_feed
from Server.issuer import SYNTHETIC_ISSUER
from Server.leases import LeaseManager
from Server.poll import apply_feed, initialize_ledger
from Server.service_access import SERVICE_AUDIENCE, ServiceAccess, ServiceIdentity
from Server.tests.test_authority import fixture
from Server.tokens import SyntheticTokenVerifier


FEED_URL = "https://feeds.example.org/show.xml"
EMPTY_FEED = parse_feed(b"<rss><channel><title>Feed</title></channel></rss>",
                        feed_url=FEED_URL, allowed_enclosure_origins={"https://cdn.example.org"})


class MutableClock:
    def __init__(self, value: datetime) -> None:
        self.value = value

    def __call__(self) -> datetime:
        return self.value


class FeedDecisionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-authority-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-decisions"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        values = fixture()
        self.local_scope = dict(values["snapshot"]["scope"], feedID=derive_podcast_feed(FEED_URL))
        self.snapshot = copy.deepcopy(values["snapshot"])
        self.snapshot = make_snapshot(self.local_scope, self.snapshot["records"])
        self.store.register_local_scope(self.local_scope)
        begun = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginOptIn", "scope": self.local_scope,
            "journalID": "journal-decisions", "journalGeneration": 2,
            "transferID": "transfer-decisions", "snapshot": self.snapshot,
        })
        self.assertTrue(begun["accepted"], begun)
        activated = handle_request(self.store, {
            "protocolVersion": 1, "operation": "activateOptIn", "scope": self.local_scope,
            "journalID": "journal-decisions", "journalGeneration": 2,
            "transferID": "transfer-decisions", "snapshotDigest": self.snapshot["digest"],
            "snapshotCount": self.snapshot["recordCount"],
        })
        self.assertTrue(activated["accepted"], activated)
        self.scope = activated["state"]["scope"]
        self.now = MutableClock(datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc))

    def tearDown(self) -> None:
        self.parent.cleanup()

    def _snapshot(self) -> dict:
        return self.store.with_active_scope_transaction(self.scope,
                                                        lambda _connection, _scope, snapshot: snapshot)

    def _set_policy(self, **changes: object) -> None:
        def update(connection, scope, snapshot):
            records = copy.deepcopy(snapshot["records"])
            next(row["policy"] for row in records if row["kind"] == "policy").update(changes)
            return self.store.replace_active_snapshot(connection, scope, snapshot["digest"],
                                                      make_snapshot(scope, records))
        self.store.with_active_scope_transaction(self.scope, update)

    def _apply_empty_initial_poll(self) -> None:
        _state, _baseline, digest = initialize_ledger(
            self.store, self.scope, FEED_URL, self.now(), subscription_horizon_ms=1_577_836_800_000)
        first = apply_feed(self.store, self.scope, parsed=EMPTY_FEED, etag="empty-1",
                           now=self.now(), expected_snapshot_digest=digest)
        self.assertTrue(first.changed)

    def _apply_items(self, items: str, etag: str):
        parsed = parse_feed(f"<rss><channel>{items}</channel></rss>".encode(),
                            feed_url=FEED_URL,
                            allowed_enclosure_origins={"https://cdn.example.org"})
        current = self._snapshot()
        result = apply_feed(self.store, self.scope, parsed=parsed, etag=etag,
                            now=self.now(), expected_snapshot_digest=current["digest"])
        self.assertTrue(result.changed)
        return parsed

    def _worker_access(self):
        issuer = SyntheticIssuer()
        scheduler = ServiceIdentity("scheduler", "scheduler-service", self.scope["projectID"])
        worker = ServiceIdentity("worker", "worker-service", self.scope["projectID"])
        access = ServiceAccess(verifier=SyntheticTokenVerifier(issuer.public_key, audience=SERVICE_AUDIENCE),
                               scheduler=scheduler, worker=worker, scope=self.scope,
                               clock=lambda: int(self.now().timestamp()))
        token = issuer.issue(subject=worker.subject, principal=worker.principal,
                             project_id=worker.project_id, audience=SERVICE_AUDIENCE,
                             issuer=SYNTHETIC_ISSUER,
                             expires_at=int(self.now().timestamp()) + 600)
        return access, access.authorize_worker(token)

    def _intent_rows(self, episode_id: str) -> list[dict]:
        return self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: [dict(row) for row in connection.execute(
                "SELECT intent_id,intent_kind,policy_version,state,defer_until_ms,defer_reason,deferral_count "
                "FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? "
                "ORDER BY created_at_ms,intent_id",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], episode_id),
            ).fetchall()],
        )

    def _catalog_row(self, episode_id: str) -> dict:
        return self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: dict(connection.execute(
                "SELECT decision,decision_source,eligibility,duplicate_state,lifecycle,policy_version,intent_id "
                "FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], episode_id),
            ).fetchone()),
        )

    def _lease_status(self, episode_id: str, intent_id: str) -> str | None:
        return self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: (row["status"] if (row := connection.execute(
                "SELECT status FROM feed_leases WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=? AND intent_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], episode_id, intent_id),
            ).fetchone()) is not None else None),
        )

    def test_manual_prepare_coalesces_queued_auto_and_claims_outside_window(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True,
                         offPeakStartMinute=22 * 60, offPeakEndMinute=6 * 60)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>manual-fold</guid><title>Manual Fold</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/manual-fold.mp3" length="10"/></item>',
            "manual-fold",
        )
        episode_id = parsed.episodes[0].episode_id
        before = self._snapshot()
        before_item = next(row["episode"] for row in before["records"]
                           if row["kind"] == "episode" and row["id"] == episode_id)
        decisions = FeedDecisions(store=self.store, clock=self.now)
        first = decisions.prepare_manually(self.scope, episode_id=episode_id, operation_id="manual-one")
        second = decisions.prepare_manually(self.scope, episode_id=episode_id, operation_id="manual-two")
        replay = decisions.prepare_manually(self.scope, episode_id=episode_id, operation_id="manual-two")

        rows = self._intent_rows(episode_id)
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]["intent_kind"], rows[0]["state"]), ("manual", "queued"))
        self.assertTrue(first.queued and second.queued)
        self.assertEqual(second, replay)
        after = self._snapshot()
        after_item = next(row["episode"] for row in after["records"]
                          if row["kind"] == "episode" and row["id"] == episode_id)
        self.assertEqual(after["digest"], before["digest"])
        self.assertEqual(after_item["decision"], before_item["decision"])

        access, capability = self._worker_access()
        lease = LeaseManager(store=self.store, service_access=access, clock=self.now).claim_next(
            self.scope, capability, request_id="manual-outside-window")
        self.assertIsNotNone(lease)
        self.assertEqual((lease.episode_id, lease.intent_kind), (episode_id, "manual"))
        with self.assertRaisesRegex(DecisionRejected, "work_already_pending_or_deferred"):
            decisions.prepare_manually(self.scope, episode_id=episode_id, operation_id="manual-while-leased")
        self.assertEqual(len(self._intent_rows(episode_id)), 1)

    def test_manual_held_duplicate_then_different_does_not_add_automatic_work(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True,
                         offPeakStartMinute=0, offPeakEndMinute=1439)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>duplicate-a</guid><title>Repeated Show</title>'
            '<pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/duplicate-a.mp3" length="10"/></item>'
            '<item><guid>duplicate-b</guid><title>Repeated Show</title>'
            '<pubDate>Sat, 12 Dec 2026 10:00:45 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/duplicate-b.mp3" length="10"/></item>',
            "held-duplicates",
        )
        held_id = parsed.episodes[1].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        for operation_id in ("held-manual-one", "held-manual-two"):
            self.assertTrue(decisions.prepare_manually(
                self.scope, episode_id=held_id, operation_id=operation_id).queued)
        version = decisions.current_policy_version(self.scope)
        rebound = decisions.replace_rules(self.scope, [
            MatchRule("held-unrelated", "title", "Elsewhere", None, "skip"),
        ], expected_policy_version=version)
        self.assertEqual(self._catalog_row(held_id)["duplicate_state"], "held")
        self.assertEqual(next(row for row in self._intent_rows(held_id) if row["state"] == "queued")["policy_version"],
                         rebound)
        resolved = decisions.resolve_duplicate(self.scope, episode_id=held_id,
                                               resolution="different", operation_id="held-different")
        self.assertFalse(resolved.queued)
        rows = self._intent_rows(held_id)
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]["intent_kind"], rows[0]["state"]), ("manual", "queued"))
        item = next(row["episode"] for row in self._snapshot()["records"]
                    if row["kind"] == "episode" and row["id"] == held_id)
        self.assertEqual(item["duplicateState"], "different")
        self.assertEqual(item["decision"], "undecided")

    def test_manual_prepare_preserves_capacity_and_worker_deferrals_and_tombstones(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True, keptLimit=4,
                         offPeakStartMinute=0, offPeakEndMinute=1439)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>capacity-one</guid><title>Capacity One</title>'
            '<pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/capacity-one.mp3" length="10"/></item>'
            '<item><guid>capacity-two</guid><title>Capacity Two</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/capacity-two.mp3" length="10"/></item>',
            "capacity-deferral",
        )
        decisions = FeedDecisions(store=self.store, clock=self.now)
        first_id, second_id = (episode.episode_id for episode in parsed.episodes)
        with self.assertRaisesRegex(DecisionRejected, "work_deferred_for_capacity"):
            decisions.prepare_manually(self.scope, episode_id=second_id, operation_id="capacity-manual")
        self.assertEqual(self._intent_rows(second_id), [])

        access, capability = self._worker_access()
        leases = LeaseManager(store=self.store, service_access=access, clock=self.now)
        lease = leases.claim_next(self.scope, capability, request_id="defer-capacity-one")
        self.assertIsNotNone(lease)
        self.assertEqual(lease.episode_id, first_id)
        leases.defer(lease, capability, until=datetime.fromtimestamp(
            self.now().timestamp() + 60, timezone.utc), reason="provider-rate-limited")
        deferred_before = self._intent_rows(first_id)
        with self.assertRaisesRegex(DecisionRejected, "work_already_pending_or_deferred"):
            decisions.prepare_manually(self.scope, episode_id=first_id, operation_id="deferred-manual")
        self.assertEqual(self._intent_rows(first_id), deferred_before)

        held = self._apply_items(
            '<item><guid>tombstone-a</guid><title>Same Recording</title>'
            '<pubDate>Sat, 12 Dec 2026 09:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/tombstone-a.mp3" length="10"/></item>'
            '<item><guid>tombstone-b</guid><title>Same Recording</title>'
            '<pubDate>Sat, 12 Dec 2026 09:00:30 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/tombstone-b.mp3" length="10"/></item>',
            "same-tombstone",
        )
        tombstone_id = held.episodes[1].episode_id
        decisions.resolve_duplicate(self.scope, episode_id=tombstone_id,
                                    resolution="same", operation_id="same-tombstone")
        with self.assertRaisesRegex(DecisionRejected, "episode_not_admitted|tombstone_cannot_be_prepared"):
            decisions.prepare_manually(self.scope, episode_id=tombstone_id, operation_id="tombstone-manual")
        self.assertEqual(self._intent_rows(tombstone_id), [])

    def test_same_rules_are_noop_for_leased_automatic_work(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True,
                         offPeakStartMinute=0, offPeakEndMinute=1439)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>noop-auto</guid><title>Noop Automatic</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/noop-auto.mp3" length="10"/></item>',
            "noop-auto",
        )
        episode_id = parsed.episodes[0].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        access, capability = self._worker_access()
        leases = LeaseManager(store=self.store, service_access=access, clock=self.now)
        lease = leases.claim_next(self.scope, capability, request_id="noop-auto-worker")
        self.assertIsNotNone(lease)
        version = decisions.current_policy_version(self.scope)
        self.assertEqual(decisions.replace_rules(self.scope, [], expected_policy_version=version), version)
        with self.assertRaisesRegex(DecisionRejected, "stale_policy"):
            decisions.replace_rules(self.scope, [], expected_policy_version="sha256:stale")
        self.assertEqual(self._lease_status(episode_id, lease.intent_id), "leased")
        self.assertEqual(self._intent_rows(episode_id)[0]["state"], "leased")
        self.assertTrue(leases.begin_execution(lease, capability))

    def test_same_rules_are_noop_for_leased_manual_work(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=False, autoPrepare=True,
                         offPeakStartMinute=22 * 60, offPeakEndMinute=6 * 60)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>noop-manual</guid><title>Noop Manual</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/noop-manual.mp3" length="10"/></item>',
            "noop-manual",
        )
        episode_id = parsed.episodes[0].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        decisions.prepare_manually(self.scope, episode_id=episode_id, operation_id="noop-manual")
        access, capability = self._worker_access()
        leases = LeaseManager(store=self.store, service_access=access, clock=self.now)
        lease = leases.claim_next(self.scope, capability, request_id="noop-manual-worker")
        self.assertIsNotNone(lease)
        version = decisions.current_policy_version(self.scope)
        self.assertEqual(decisions.replace_rules(self.scope, [], expected_policy_version=version), version)
        self.assertEqual(self._lease_status(episode_id, lease.intent_id), "leased")
        self.assertTrue(leases.begin_execution(lease, capability))

    def test_changed_rules_rebind_unstarted_manual_work_and_park_claimed_work(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=False, autoPrepare=True,
                         offPeakStartMinute=22 * 60, offPeakEndMinute=6 * 60)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>manual-rebind</guid><title>Manual Rebind</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/manual-rebind.mp3" length="10"/></item>',
            "manual-rebind",
        )
        episode_id = parsed.episodes[0].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        decisions.prepare_manually(self.scope, episode_id=episode_id, operation_id="manual-rebind")
        old_version = decisions.current_policy_version(self.scope)
        new_version = decisions.replace_rules(self.scope, [
            MatchRule("unrelated", "title", "Elsewhere", None, "skip"),
        ], expected_policy_version=old_version)
        row = self._intent_rows(episode_id)[0]
        self.assertEqual((row["intent_kind"], row["state"], row["policy_version"]),
                         ("manual", "queued", new_version))
        before = self._catalog_row(episode_id)
        self.assertEqual((before["decision"], before["decision_source"], before["duplicate_state"]),
                         ("undecided", "automatic-policy", "none"))
        access, capability = self._worker_access()
        lease = LeaseManager(store=self.store, service_access=access, clock=self.now).claim_next(
            self.scope, capability, request_id="manual-after-rule-change")
        self.assertIsNotNone(lease)
        self.assertEqual(lease.intent_kind, "manual")

    def test_changed_rules_park_claimed_manual_work(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=False, autoPrepare=True,
                         offPeakStartMinute=22 * 60, offPeakEndMinute=6 * 60)
        self._apply_empty_initial_poll()
        parsed_started = self._apply_items(
            '<item><guid>manual-park</guid><title>Manual Park</title>'
            '<pubDate>Sat, 12 Dec 2026 11:30:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/manual-park.mp3" length="10"/></item>',
            "manual-park",
        )
        started_id = parsed_started.episodes[0].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        decisions.prepare_manually(self.scope, episode_id=started_id, operation_id="manual-park")
        access, capability = self._worker_access()
        started_lease = LeaseManager(store=self.store, service_access=access, clock=self.now).claim_next(
            self.scope, capability, request_id="manual-before-rule-change")
        self.assertIsNotNone(started_lease)
        self.assertEqual(started_lease.episode_id, started_id)
        current_version = decisions.current_policy_version(self.scope)
        held_version = decisions.replace_rules(self.scope, [
            MatchRule("unrelated-park", "title", "Elsewhere", None, "skip"),
        ], expected_policy_version=current_version)
        self.assertEqual(self._intent_rows(started_id)[0]["state"], "held_for_review")
        self.assertEqual(self._catalog_row(started_id)["lifecycle"], "held_for_review")
        self.assertEqual(self._lease_status(started_id, started_lease.intent_id), "fenced")
        self.assertEqual(self._catalog_row(started_id)["policy_version"], held_version)
        self.assertNotEqual(held_version, current_version)

    def test_auto_intent_revival_reuses_only_unstarted_superseded_id(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True,
                         offPeakStartMinute=22 * 60, offPeakEndMinute=6 * 60)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>auto-revive</guid><title>Auto Revive</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/auto-revive.mp3" length="10"/></item>',
            "auto-revive",
        )
        episode_id = parsed.episodes[0].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        original_id = self._intent_rows(episode_id)[0]["intent_id"]
        version = decisions.current_policy_version(self.scope)
        version = decisions.replace_rules(self.scope, [
            MatchRule("unrelated", "title", "Elsewhere", None, "skip"),
        ], expected_policy_version=version)
        latest_queued = next(row for row in self._intent_rows(episode_id) if row["state"] == "queued")
        self.assertNotEqual(latest_queued["intent_id"], original_id)
        version = decisions.replace_rules(self.scope, [], expected_policy_version=version)
        rows = self._intent_rows(episode_id)
        restored = next(row for row in rows if row["intent_id"] == original_id)
        self.assertEqual((restored["intent_kind"], restored["state"], restored["policy_version"]),
                         ("automatic", "queued", version))

    def test_rule_reapply_never_revives_cancelled_work(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True,
                         offPeakStartMinute=22 * 60, offPeakEndMinute=6 * 60)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>auto-cancelled</guid><title>Auto Cancelled</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/auto-cancelled.mp3" length="10"/></item>',
            "auto-cancelled",
        )
        episode_id = parsed.episodes[0].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        original_id = self._intent_rows(episode_id)[0]["intent_id"]
        leases = LeaseManager(store=self.store, service_access=self._worker_access()[0], clock=self.now)
        self.assertTrue(leases.cancel(self.scope, episode_id=episode_id, intent_id=original_id))
        version = decisions.current_policy_version(self.scope)
        version = decisions.replace_rules(self.scope, [
            MatchRule("cancel-unrelated", "title", "Elsewhere", None, "skip"),
        ], expected_policy_version=version)
        version = decisions.replace_rules(self.scope, [], expected_policy_version=version)
        rows = self._intent_rows(episode_id)
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]["intent_id"], rows[0]["state"]), (original_id, "cancelled"))

    def test_skip_and_same_fence_manual_and_deferred_work(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=False, autoPrepare=True,
                         offPeakStartMinute=22 * 60, offPeakEndMinute=6 * 60)
        self._apply_empty_initial_poll()
        decisions = FeedDecisions(store=self.store, clock=self.now)
        access, capability = self._worker_access()
        leases = LeaseManager(store=self.store, service_access=access, clock=self.now)
        single = self._apply_items(
            '<item><guid>manual-skip</guid><title>Manual Skip</title>'
            '<pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/manual-skip.mp3" length="10"/></item>',
            "manual-skip",
        )
        skip_id = single.episodes[0].episode_id
        decisions.prepare_manually(self.scope, episode_id=skip_id, operation_id="skip-manual")
        skip_lease = leases.claim_next(self.scope, capability, request_id="skip-manual-worker")
        self.assertIsNotNone(skip_lease)
        leases.defer(skip_lease, capability, until=datetime.fromtimestamp(
            self.now().timestamp() + 60, timezone.utc), reason="provider-rate-limited")
        decisions.decide(self.scope, episode_id=skip_id, decision="skip", operation_id="skip-manual-choice")
        self.assertEqual(self._intent_rows(skip_id)[0]["state"], "superseded")
        self.assertEqual(self._lease_status(skip_id, skip_lease.intent_id), "fenced")
        self.assertEqual(self._intent_rows(skip_id)[0]["deferral_count"], 1)

        duplicates = self._apply_items(
            '<item><guid>same-a</guid><title>Same Work</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/same-a.mp3" length="10"/></item>'
            '<item><guid>same-b</guid><title>Same Work</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:30 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/same-b.mp3" length="10"/></item>',
            "same-manual-work",
        )
        same_id = duplicates.episodes[1].episode_id
        decisions.prepare_manually(self.scope, episode_id=same_id, operation_id="same-manual")
        same_lease = leases.claim_next(self.scope, capability, request_id="same-manual-worker")
        self.assertIsNotNone(same_lease)
        self.assertEqual(same_lease.episode_id, same_id)
        leases.defer(same_lease, capability, until=datetime.fromtimestamp(
            self.now().timestamp() + 60, timezone.utc), reason="provider-rate-limited")
        decisions.resolve_duplicate(self.scope, episode_id=same_id, resolution="same",
                                    operation_id="same-manual-resolution")
        self.assertEqual(self._intent_rows(same_id)[0]["state"], "superseded")
        self.assertEqual(self._lease_status(same_id, same_lease.intent_id), "fenced")
        self.assertEqual(self._intent_rows(same_id)[0]["deferral_count"], 1)
        self.assertEqual(self._catalog_row(same_id)["duplicate_state"], "same")
        version = decisions.current_policy_version(self.scope)
        decisions.replace_rules(self.scope, [
            MatchRule("tombstone-unrelated", "title", "Elsewhere", None, "skip"),
        ], expected_policy_version=version)
        self.assertEqual(self._catalog_row(same_id)["duplicate_state"], "same")
        self.assertEqual(self._catalog_row(same_id)["eligibility"], "excluded")
        self.assertEqual(self._intent_rows(same_id)[0]["state"], "superseded")

    def test_explicit_keep_preserves_existing_job_and_queues_new_keep_with_auto_keep_off(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True,
                         offPeakStartMinute=0, offPeakEndMinute=1439)
        self._apply_empty_initial_poll()
        parsed = self._apply_items(
            '<item><guid>keep-existing</guid><title>Keep Existing</title>'
            '<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/keep-existing.mp3" length="10"/></item>',
            "keep-existing",
        )
        episode_id = parsed.episodes[0].episode_id
        decisions = FeedDecisions(store=self.store, clock=self.now)
        original = self._intent_rows(episode_id)[0]["intent_id"]
        decisions.decide(self.scope, episode_id=episode_id, decision="keep", operation_id="manual-keep-existing")
        self.assertEqual(self._intent_rows(episode_id)[0]["intent_id"], original)
        self.assertEqual(self._intent_rows(episode_id)[0]["state"], "queued")
        version = decisions.current_policy_version(self.scope)
        version = decisions.replace_rules(self.scope, [
            MatchRule("unrelated", "title", "Elsewhere", None, "skip"),
        ], expected_policy_version=version)
        row = self._intent_rows(episode_id)[0]
        self.assertEqual((row["intent_id"], row["state"], row["policy_version"]),
                         (original, "queued", version))
        self.assertEqual(self._catalog_row(episode_id)["decision_source"], "manual")

        self._set_policy(autoKeep=False)
        initialize_ledger(self.store, self.scope, FEED_URL, self.now())
        parsed_new = self._apply_items(
            '<item><guid>keep-new</guid><title>Keep New</title>'
            '<pubDate>Sat, 12 Dec 2026 11:30:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/keep-new.mp3" length="10"/></item>',
            "keep-new",
        )
        new_id = parsed_new.episodes[0].episode_id
        self.assertEqual(self._catalog_row(new_id)["decision"], "undecided")
        result = decisions.decide(self.scope, episode_id=new_id, decision="keep", operation_id="manual-keep-new")
        self.assertTrue(result.queued)
        queued = self._intent_rows(new_id)
        self.assertEqual(len(queued), 1)
        self.assertEqual((queued[0]["intent_kind"], queued[0]["state"]), ("automatic", "queued"))

    def test_rule_change_retires_new_skip_while_auto_keep_is_off_and_preserves_started_row(self) -> None:
        self._set_policy(autoDownload=True, autoKeep=True, autoPrepare=True,
                         offPeakStartMinute=0, offPeakEndMinute=1439)
        self._apply_empty_initial_poll()
        xml = ("<rss><channel>"
               '<item><guid>started</guid><title>Started Episode</title><pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>'
               '<enclosure url="https://cdn.example.org/started.mp3" length="10"/></item>'
               '<item><guid>unstarted</guid><title>New Skip Episode</title><pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>'
               '<enclosure url="https://cdn.example.org/unstarted.mp3" length="11"/></item>'
               "</channel></rss>")
        parsed = parse_feed(xml.encode(), feed_url=FEED_URL,
                            allowed_enclosure_origins={"https://cdn.example.org"})
        current = self._snapshot()
        applied = apply_feed(self.store, self.scope, parsed=parsed, etag="new-items",
                             now=self.now(), expected_snapshot_digest=current["digest"])
        self.assertTrue(applied.changed)

        issuer = SyntheticIssuer()
        scheduler = ServiceIdentity("scheduler", "scheduler-service", self.scope["projectID"])
        worker = ServiceIdentity("worker", "worker-service", self.scope["projectID"])
        access = ServiceAccess(verifier=SyntheticTokenVerifier(issuer.public_key, audience=SERVICE_AUDIENCE),
                               scheduler=scheduler, worker=worker, scope=self.scope,
                               clock=lambda: int(self.now().timestamp()))
        worker_token = issuer.issue(subject=worker.subject, principal=worker.principal,
                                    project_id=worker.project_id, audience=SERVICE_AUDIENCE,
                                    issuer=SYNTHETIC_ISSUER,
                                    expires_at=int(self.now().timestamp()) + 600)
        capability = access.authorize_worker(worker_token)
        leases = LeaseManager(store=self.store, service_access=access, clock=self.now)
        started = leases.claim_next(self.scope, capability, request_id="started-request")
        self.assertIsNotNone(started)
        self.assertEqual(started.episode_id, parsed.episodes[0].episode_id)

        self._set_policy(autoKeep=False)
        initialize_ledger(self.store, self.scope, FEED_URL, self.now())
        decisions = FeedDecisions(store=self.store, clock=self.now)
        version = decisions.current_policy_version(self.scope)
        decisions.replace_rules(self.scope, [
            MatchRule("skip-new", "title", "Skip", None, "skip"),
        ], expected_policy_version=version)

        after = self._snapshot()
        records = {row["id"]: row["episode"] for row in after["records"] if row["kind"] == "episode"}
        started_item = records[parsed.episodes[0].episode_id]
        skipped_item = records[parsed.episodes[1].episode_id]
        self.assertEqual(started_item["decision"], "keep")
        self.assertEqual(started_item["eligibility"], "eligible")
        catalog = self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: connection.execute(
                "SELECT lifecycle FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], parsed.episodes[0].episode_id),
            ).fetchone()["lifecycle"],
        )
        self.assertEqual(catalog, "held_for_review")
        self.assertEqual(skipped_item["decision"], "skip")
        self.assertEqual(skipped_item["eligibility"], "excluded")

    def test_undo_at_exact_deadline_commits_seal_before_denial(self) -> None:
        initialize_ledger(self.store, self.scope, FEED_URL, self.now())
        decisions = FeedDecisions(store=self.store, clock=self.now)
        reservation = decisions.reserve_manual_completion(self.scope, episode_id="episode-c",
                                                           operation_id="complete-c")
        self.now.value = datetime.fromtimestamp(reservation.undo_deadline_ms / 1000, timezone.utc)
        with self.assertRaisesRegex(DecisionRejected, "undo_window_expired"):
            decisions.undo_manual_completion(self.scope, episode_id="episode-c", operation_id="complete-c")
        self.now.value = datetime.fromtimestamp((reservation.undo_deadline_ms - 7_000) / 1000, timezone.utc)
        with self.assertRaisesRegex(DecisionRejected, "undo_window_expired"):
            decisions.undo_manual_completion(self.scope, episode_id="episode-c", operation_id="complete-c")
        state = self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: connection.execute(
                "SELECT state FROM feed_capacity_reservations WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND operation_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], "complete-c"),
            ).fetchone()["state"],
        )
        self.assertEqual(state, "sealed")


if __name__ == "__main__":
    unittest.main(verbosity=2)
