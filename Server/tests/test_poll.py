"""Publisher-order duplicate holds and subscription-horizon admission checks."""

from __future__ import annotations

import copy
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from Server.auth_fixture import SyntheticIssuer
from Server.authority import handle_request
from Server.authority_snapshot import make_snapshot
from Server.authority_store import SQLiteAuthorityStore
from Server.feed_xml import FeedRejected, parse_feed
from Server.identity import derive_podcast_feed
from Server.issuer import SYNTHETIC_ISSUER
from Server.poll import apply_feed, initialize_ledger
from Server.scheduler import FeedRegistration, FeedScheduler
from Server.service_access import SERVICE_AUDIENCE, ServiceAccess, ServiceIdentity
from Server.tests.test_authority import fixture
from Server.tokens import SyntheticTokenVerifier


FEED_URL = "https://feeds.example.org/show.xml"
ASSETS = {"https://cdn.example.org"}
NOW = datetime(2026, 12, 12, 12, 0, tzinfo=timezone.utc)
FEED_ORIGINS = frozenset({"https://feeds.example.org"})


class MutableClock:
    def __init__(self, value: datetime) -> None:
        self.value = value

    def __call__(self) -> datetime:
        return self.value


class SequenceFetcher:
    def __init__(self, responses: list[tuple[bytes, str]]) -> None:
        self.responses = list(responses)
        self.calls = 0

    def fetch(self, *, feed_id: str, resource: str, url: str):
        if resource != "feed" or not feed_id or url != FEED_URL or self.calls >= len(self.responses):
            raise AssertionError("unexpected synthetic feed fetch")
        body, etag = self.responses[self.calls]
        self.calls += 1
        return SimpleNamespace(body=body, byte_count=len(body), content_sha256="0" * 64,
                               content_type="application/rss+xml", etag=etag)


class FeedPollTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-authority-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-poll"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        values = fixture()
        self.local_scope = dict(values["snapshot"]["scope"], feedID=derive_podcast_feed(FEED_URL))
        snapshot = make_snapshot(self.local_scope, copy.deepcopy(values["snapshot"]["records"]))
        self.store.register_local_scope(self.local_scope)
        begun = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginOptIn", "scope": self.local_scope,
            "journalID": "journal-poll", "journalGeneration": 2,
            "transferID": "transfer-poll", "snapshot": snapshot,
        })
        self.assertTrue(begun["accepted"], begun)
        activated = handle_request(self.store, {
            "protocolVersion": 1, "operation": "activateOptIn", "scope": self.local_scope,
            "journalID": "journal-poll", "journalGeneration": 2,
            "transferID": "transfer-poll", "snapshotDigest": snapshot["digest"],
            "snapshotCount": snapshot["recordCount"],
        })
        self.assertTrue(activated["accepted"], activated)
        self.scope = activated["state"]["scope"]
        self.clock = MutableClock(NOW)
        _state, _baseline, digest = initialize_ledger(
            self.store, self.scope, FEED_URL, NOW, subscription_horizon_ms=1_577_836_800_000)
        initial = parse_feed(b"<rss><channel><title>Feed</title></channel></rss>",
                             feed_url=FEED_URL, allowed_enclosure_origins=ASSETS)
        result = apply_feed(self.store, self.scope, parsed=initial, etag="baseline",
                            now=NOW, expected_snapshot_digest=digest)
        self.assertTrue(result.changed)

    def tearDown(self) -> None:
        self.parent.cleanup()

    def _snapshot(self) -> dict:
        return self.store.with_active_scope_transaction(self.scope,
                                                        lambda _connection, _scope, snapshot: snapshot)

    def _feed(self, items: str):
        return parse_feed(f"<rss><channel>{items}</channel></rss>".encode(),
                          feed_url=FEED_URL, allowed_enclosure_origins=ASSETS)

    def _scheduler(self, fetcher, *, asset_origins=ASSETS, store=None):
        issuer = SyntheticIssuer()
        scheduler_identity = ServiceIdentity("scheduler-poll", "scheduler-poll-service",
                                             self.scope["projectID"])
        worker_identity = ServiceIdentity("worker-poll", "worker-poll-service",
                                          self.scope["projectID"])
        access = ServiceAccess(
            verifier=SyntheticTokenVerifier(issuer.public_key, audience=SERVICE_AUDIENCE),
            scheduler=scheduler_identity, worker=worker_identity, scope=self.scope,
            clock=lambda: int(self.clock().timestamp()),
        )
        token = issuer.issue(subject=scheduler_identity.subject,
                             principal=scheduler_identity.principal,
                             project_id=scheduler_identity.project_id,
                             audience=SERVICE_AUDIENCE, issuer=SYNTHETIC_ISSUER,
                             expires_at=int(self.clock().timestamp()) + 600)
        registration = FeedRegistration(
            self.scope, FEED_URL, FEED_ORIGINS, frozenset(asset_origins),
            subscription_horizon_ms=1_577_836_800_000,
        )
        return FeedScheduler(store=store or self.store, registration=registration,
                             fetcher=fetcher, service_access=access, clock=self.clock), token

    def _feed_state(self):
        return self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: dict(connection.execute(
                "SELECT etag,cursor_sequence,last_poll_ms FROM feed_state WHERE owner_id=? "
                "AND project_id=? AND feed_id=? AND epoch=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
            ).fetchone()),
        )

    def _latest_feed_event(self):
        return self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: dict(connection.execute(
                "SELECT state,message,created_at_ms FROM feed_work_events WHERE owner_id=? "
                "AND project_id=? AND feed_id=? AND epoch=? AND episode_id='' AND intent_id='' "
                "ORDER BY event_id DESC LIMIT 1",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
            ).fetchone()),
        )

    def test_changed_body_with_unchanged_etag_is_applied(self) -> None:
        first = ("<item><guid>unchanged-one</guid><title>One</title>"
                 "<pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>"
                 "<enclosure url=\"https://cdn.example.org/one.mp3\" length=\"10\"/></item>")
        second = first + ("<item><guid>unchanged-two</guid><title>Two</title>"
                          "<pubDate>Sat, 12 Dec 2026 11:00:00 GMT</pubDate>"
                          "<enclosure url=\"https://cdn.example.org/two.mp3\" length=\"11\"/></item>")
        bodies = [f"<rss><channel>{items}</channel></rss>".encode() for items in (first, second)]
        fetcher = SequenceFetcher([(body, 'W/"unchanged"') for body in bodies])
        scheduler, token = self._scheduler(fetcher)

        initial = scheduler.poll_once(token)
        updated = scheduler.poll_once(token)

        self.assertEqual((initial.item_count, updated.item_count), (1, 2))
        self.assertEqual(updated.cursor_sequence, initial.cursor_sequence + 1)
        self.assertNotEqual(updated.snapshot_digest, initial.snapshot_digest)
        expected_ids = {episode.episode_id for episode in self._feed(second).episodes}
        episode_ids = {row["id"] for row in self._snapshot()["records"] if row["kind"] == "episode"}
        self.assertEqual(len(expected_ids), 2)
        self.assertTrue(expected_ids <= episode_ids)
        self.assertNotEqual(self._feed_state()["etag"], 'W/"unchanged"')

    def test_identical_bytes_skip_parse_across_restart_and_finish_progress(self) -> None:
        body = ("<rss><channel><item><guid>same-bytes</guid><title>Same Bytes</title>"
                "<pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>"
                "<enclosure url=\"https://cdn.example.org/same.mp3\" length=\"10\"/>"
                "</item></channel></rss>").encode()
        fetcher = SequenceFetcher([(body, 'W/"first"'), (body, 'W/"second"'), (body, 'W/"third"')])
        scheduler, token = self._scheduler(fetcher)
        from Server.scheduler import parse_feed as scheduler_parser

        with patch("Server.scheduler.parse_feed", wraps=scheduler_parser) as parser:
            first = scheduler.poll_once(token)
            self.clock.value = datetime.fromtimestamp(NOW.timestamp() + 60, timezone.utc)
            second = scheduler.poll_once(token)
            restarted_store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
            restarted, restarted_token = self._scheduler(fetcher, store=restarted_store)
            self.clock.value = datetime.fromtimestamp(NOW.timestamp() + 120, timezone.utc)
            third = restarted.poll_once(restarted_token)

        self.assertEqual(parser.call_count, 1)
        self.assertEqual([first.cursor_sequence, second.cursor_sequence, third.cursor_sequence],
                         [first.cursor_sequence] * 3)
        self.assertEqual([second.item_count, third.item_count], [1, 1])
        self.assertTrue(second.duplicate_etag and third.duplicate_etag)
        self.assertFalse(second.changed or third.changed)
        self.assertEqual(self._feed_state()["cursor_sequence"], first.cursor_sequence)
        self.assertEqual(self._feed_state()["last_poll_ms"], int(self.clock().timestamp() * 1000))
        self.assertEqual(self._latest_feed_event()["state"], "complete")
        self.assertEqual(self._latest_feed_event()["message"], "feed_received")
        self.assertTrue(self._feed_state()["etag"].startswith("sha256:"))

    def test_changed_asset_allowlist_forces_revalidation(self) -> None:
        body = ("<rss><channel><item><guid>allowlist-check</guid><title>Allowlist</title>"
                "<pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>"
                "<enclosure url=\"https://cdn.example.org/allowlist.mp3\" length=\"10\"/>"
                "</item></channel></rss>").encode()
        fetcher = SequenceFetcher([(body, "one"), (body, "two")])
        scheduler, token = self._scheduler(fetcher)
        scheduler.poll_once(token)
        restricted, restricted_token = self._scheduler(
            fetcher, asset_origins={"https://other.example.net"})
        from Server.scheduler import parse_feed as scheduler_parser

        with patch("Server.scheduler.parse_feed", wraps=scheduler_parser) as parser:
            with self.assertRaisesRegex(FeedRejected, "enclosure_origin_not_allowlisted"):
                restricted.poll_once(restricted_token)
        self.assertEqual(parser.call_count, 1)
        self.assertEqual(self._latest_feed_event()["state"], "poll_failed")

    def test_old_metadata_corrected_copies_and_publisher_order_hold_both_newcomers(self) -> None:
        first = self._feed(
            '<item><guid>a</guid><title>X</title><pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/a.mp3" length="10"/></item>')
        current = self._snapshot()
        apply_feed(self.store, self.scope, parsed=first, etag="first-a", now=NOW,
                   expected_snapshot_digest=current["digest"])

        refresh = self._feed(
            '<item><guid>a</guid><title>Y</title><pubDate>Sat, 12 Dec 2026 10:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/a.mp3" length="10"/></item>'
            '<item><guid>b</guid><title>X</title><pubDate>Sat, 12 Dec 2026 10:00:45 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/b.mp3" length="10"/></item>'
            '<item><guid>c</guid><title>Y</title><pubDate>Sat, 12 Dec 2026 10:00:30 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/c.mp3" length="10"/></item>')
        current = self._snapshot()
        apply_feed(self.store, self.scope, parsed=refresh, etag="corrected-and-new",
                   now=NOW, expected_snapshot_digest=current["digest"])
        state = self._snapshot()
        episodes = {row["id"]: row["episode"] for row in state["records"] if row["kind"] == "episode"}
        for newcomer in refresh.episodes[1:]:
            with self.subTest(episode=newcomer.guid):
                value = episodes[newcomer.episode_id]
                self.assertEqual(value["duplicateState"], "held")
                self.assertEqual(value["duplicateMembers"], sorted((first.episodes[0].episode_id,
                                                                    newcomer.episode_id)))
                self.assertEqual(value["decision"], "undecided")

    def test_new_old_and_undated_rows_do_not_enter_automatic_keep(self) -> None:
        rows = self._feed(
            '<item><guid>old</guid><title>Old Post</title><pubDate>Mon, 01 Jan 2001 00:00:00 GMT</pubDate>'
            '<enclosure url="https://cdn.example.org/old.mp3" length="10"/></item>'
            '<item><guid>undated</guid><title>Undated Post</title>'
            '<enclosure url="https://cdn.example.org/undated.mp3" length="10"/></item>')
        current = self._snapshot()
        apply_feed(self.store, self.scope, parsed=rows, etag="old-and-undated", now=NOW,
                   expected_snapshot_digest=current["digest"])
        state = self._snapshot()
        episodes = {row["id"]: row["episode"] for row in state["records"] if row["kind"] == "episode"}
        for episode in rows.episodes:
            with self.subTest(guid=episode.guid):
                self.assertEqual(episodes[episode.episode_id]["decision"], "undecided")
                self.assertNotIn("preparedRevisionID", episodes[episode.episode_id])
        lifecycle = self.store.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: {
                row["episode_id"]: row["lifecycle"]
                for row in connection.execute(
                    "SELECT episode_id,lifecycle FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                    (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
                ).fetchall()
            },
        )
        self.assertEqual(lifecycle[rows.episodes[0].episode_id], "held_for_review")
        self.assertEqual(lifecycle[rows.episodes[1].episode_id], "held_for_review")


if __name__ == "__main__":
    unittest.main(verbosity=2)
