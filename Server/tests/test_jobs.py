"""Synthetic end-to-end worker tests with real authority, fetch, and object adapters."""

from __future__ import annotations

import hashlib
import copy
import threading
import unittest
from pathlib import Path

from Server.auth_fixture import SyntheticIssuer
from Server.fetch import FetchPolicy, PublicFetcher
from Server.jobs import WorkerService
from Server.leases import LeaseManager
from Server.objects import LocalSyntheticObjectStore
from Server.originals import OriginalManager
from Server.scheduler import FeedRegistration, FeedScheduler
from Server.service_access import SERVICE_AUDIENCE, ServiceAccess, ServiceIdentity
from Server.storage import RenderedAsset
from Server.tests import test_lease
from Server.tokens import SyntheticTokenVerifier
from Server.authority_store import SQLiteAuthorityStore
from Server.authority_snapshot import make_snapshot
from Server.decisions import FeedDecisions
from Server.jobs import _revision_object_key
from Server.ffmpeg import FFmpegRejected


ASSET_BYTES = b"0123456789"
FEED_ORIGIN = "https://feeds.example.org"
ASSET_ORIGIN = "https://cdn.example.org"


class FakeResolver:
    def resolve(self, _hostname: str, *, timeout: float) -> list[str]:
        if timeout <= 0:
            raise TimeoutError("synthetic deadline")
        return ["8.8.8.8"]


class FakeResponse:
    status = 200
    connected_ip = "8.8.8.8"
    tls_verified = True

    def __init__(self, payload: bytes, content_type: str, etag: str) -> None:
        self._payload = payload
        self._offset = 0
        self.headers = (("Content-Length", str(len(payload))),
                        ("Content-Type", content_type), ("ETag", etag))

    def read(self, size: int) -> bytes:
        value = self._payload[self._offset:self._offset + size]
        self._offset += len(value)
        return value

    def close(self) -> None:
        return None


class FakeTransport:
    def __init__(self, feed_body: bytes) -> None:
        self.feed_body = feed_body
        self.asset_fetch_count = 0
        self.feed_fetch_count = 0

    def open(self, *, url, pinned_ip: str, tls_server_name: str, deadline: float):
        if pinned_ip != "8.8.8.8" or tls_server_name != url.hostname or deadline <= 0:
            raise AssertionError("unexpected fake transport request")
        if url.origin == FEED_ORIGIN:
            self.feed_fetch_count += 1
            return FakeResponse(self.feed_body, "application/rss+xml", "stable-feed-etag")
        if url.origin == ASSET_ORIGIN:
            self.asset_fetch_count += 1
            return FakeResponse(ASSET_BYTES, "application/octet-stream", "original-etag")
        raise AssertionError("fake transport received an unapproved origin")


class StubRenderer:
    def __init__(self, output_root: Path, *, mutate_original: bool = False,
                 entered: threading.Event | None = None, release: threading.Event | None = None) -> None:
        self.output_root = output_root
        self.mutate_original = mutate_original
        self.entered = entered
        self.release = release
        self.render_count = 0

    def render(self, *, original: Path, source_media_type: str, source_version,
               source_etag: str | None, episode_id: str, policy: dict,
               lease_token: str, checkpoints, progress) -> RenderedAsset:
        del source_media_type, source_version, source_etag, episode_id, checkpoints
        self.render_count += 1
        data = original.read_bytes()
        progress(completed=2, total=3, message="rendering")
        if self.mutate_original:
            original.write_bytes(b"x" * len(data))
        if self.entered is not None:
            self.entered.set()
            if self.release is None or not self.release.wait(timeout=3):
                raise TimeoutError("synthetic render gate")
        output = data + b"\nsynthetic-render"
        path = self.output_root / f"render-{self.render_count}.bin"
        path.write_bytes(output)
        return RenderedAsset(path, hashlib.sha256(output).hexdigest(), len(output),
                             "synthetic-pipeline-v1", policy["policyVersion"],
                             test_fixture=True, temporary_output=True)


class AmbiguousOriginalManager(OriginalManager):
    """Drop one post-object-write persistence response to test generation-zero recovery."""

    def __init__(self, **kwargs) -> None:
        super().__init__(**kwargs)
        self.drop_once = True

    def _persist_winner(self, lease, capability, version, *, etag, content_type="application/octet-stream"):
        if self.drop_once:
            self.drop_once = False
            raise RuntimeError("synthetic acknowledgement loss")
        return super()._persist_winner(lease, capability, version, etag=etag, content_type=content_type)


class BrokenAudioRenderer:
    def __init__(self) -> None:
        self.render_count = 0

    def render(self, **_kwargs) -> RenderedAsset:
        self.render_count += 1
        raise FFmpegRejected("ffmpeg_decode_failed")


class WorkerJobTests(unittest.TestCase):
    def setUp(self) -> None:
        self.harness = test_lease.LeaseTests()
        self.harness.setUp()
        self.addCleanup(self.harness.tearDown)
        self.feed = self.harness.feeds["one"]
        self.scope = self.feed["scope"]
        self.access = self.feed["access"]
        self.capability = self.feed["capability"]
        self.root = Path(self.harness.parent.name)
        self.object_store = LocalSyntheticObjectStore(self.root / "job-objects")
        self.render_root = self.root / "rendered"
        self.render_root.mkdir(mode=0o700)
        items = "".join(
            f'<item><guid>one-{index}</guid><title>one {index}</title>'
            f'<pubDate>Sat, 12 Dec 2026 13:{index:02d}:00 GMT</pubDate>'
            f'<enclosure url="{ASSET_ORIGIN}/one-{index}.mp3" length="{len(ASSET_BYTES)}"/></item>'
            for index in range(2)
        )
        self.feed_body = f"<rss><channel>{items}</channel></rss>".encode()
        self.transport = FakeTransport(self.feed_body)
        self.fetcher = PublicFetcher(
            policies={self.scope["feedID"]: FetchPolicy(frozenset({FEED_ORIGIN}),
                                                         frozenset({ASSET_ORIGIN}))},
            resolver=FakeResolver(), transport=self.transport,
        )
        self.leases = LeaseManager(store=self.harness.store, service_access=self.access,
                                   clock=self.harness.clock)
        self.originals = OriginalManager(store=self.harness.store, objects=self.object_store,
                                         fetcher=self.fetcher, lease_manager=self.leases,
                                         service_access=self.access, clock=self.harness.clock)

    def _worker(self, renderer: StubRenderer, *, store=None, originals=None) -> WorkerService:
        selected_store = store or self.harness.store
        selected_leases = (self.leases if selected_store is self.harness.store else
                           LeaseManager(store=selected_store, service_access=self.access,
                                        clock=self.harness.clock))
        selected_originals = originals or (self.originals if selected_store is self.harness.store else
                                            OriginalManager(store=selected_store, objects=self.object_store,
                                                            fetcher=self.fetcher, lease_manager=selected_leases,
                                                            service_access=self.access, clock=self.harness.clock))
        return WorkerService(store=selected_store, object_store=self.object_store,
                             local_objects=self.object_store, lease_manager=selected_leases,
                             originals=selected_originals, service_access=self.access,
                             renderer=renderer, clock=self.harness.clock,
                             allow_synthetic_renderer_fixtures=True)

    def _poll_duplicate(self) -> tuple[object, object]:
        issuer = SyntheticIssuer()
        scheduler = ServiceIdentity("scheduler-job", "scheduler-job-service", self.scope["projectID"])
        worker = ServiceIdentity("worker-job", "worker-job-service", self.scope["projectID"])
        access = ServiceAccess(verifier=SyntheticTokenVerifier(issuer.public_key,
                                                               audience=SERVICE_AUDIENCE),
                               scheduler=scheduler, worker=worker, scope=self.scope,
                               clock=lambda: int(self.harness.clock().timestamp()))
        token = issuer.issue(subject=scheduler.subject, project_id=scheduler.project_id,
                             principal=scheduler.principal, audience=SERVICE_AUDIENCE,
                             expires_at=int(self.harness.clock().timestamp()) + 900)
        registration = FeedRegistration(self.scope, self.feed["url"], frozenset({FEED_ORIGIN}),
                                        frozenset({ASSET_ORIGIN}), subscription_horizon_ms=1_577_836_800_000)
        poller = FeedScheduler(store=self.harness.store, registration=registration,
                               fetcher=self.fetcher, service_access=access, clock=self.harness.clock)
        return poller.poll_once(token), poller.poll_once(token)

    def _revision_count(self, store=None) -> int:
        selected = store or self.harness.store
        return selected.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: connection.execute(
                "SELECT COUNT(*) AS count FROM feed_revisions WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
            ).fetchone()["count"],
        )

    def test_pinned_original_survives_ambiguous_write_restart_and_duplicate_poll_once(self) -> None:
        lease = self.leases.claim_next(self.scope, self.capability, request_id="pin-replay")
        self.assertIsNotNone(lease)
        ambiguous = AmbiguousOriginalManager(
            store=self.harness.store, objects=self.object_store, fetcher=self.fetcher,
            lease_manager=self.leases, service_access=self.access, clock=self.harness.clock,
        )
        with self.assertRaises(RuntimeError):
            ambiguous.ensure_pinned(lease, self.capability)
        pinned = ambiguous.ensure_pinned(lease, self.capability)
        self.assertEqual(pinned.version.generation, 0)
        self.assertEqual(self.transport.asset_fetch_count, 1)
        self.leases.finish(lease, self.capability, outcome="retrying")

        restarted = SQLiteAuthorityStore.for_synthetic_test_directory(self.harness.root)
        renderer = StubRenderer(self.render_root)
        worker = self._worker(renderer, store=restarted)
        result = worker.run_one(self.scope, self.capability, request_id="job-one")
        self.assertEqual(result.state, "complete")
        self.assertEqual(self.transport.asset_fetch_count, 1)
        self.assertEqual(renderer.render_count, 1)
        first, duplicate = self._poll_duplicate()
        self.assertFalse(first.duplicate_etag)
        self.assertTrue(duplicate.duplicate_etag)
        replay = worker.run_one(self.scope, self.capability, request_id="job-one")
        self.assertEqual(replay.state, "idle")
        self.assertEqual(self._revision_count(restarted), 1)
        stored_keys = restarted.with_active_scope_transaction(
            self.scope,
            lambda connection, scope, _snapshot: {
                "originals": [row["object_key"] for row in connection.execute(
                    "SELECT object_key FROM feed_originals WHERE owner_id=? AND project_id=? "
                    "AND feed_id=? AND epoch=?",
                    (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
                ).fetchall()],
                "revisions": [row["object_key"] for row in connection.execute(
                    "SELECT object_key FROM feed_revisions WHERE owner_id=? AND project_id=? "
                    "AND feed_id=? AND epoch=?",
                    (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
                ).fetchall()],
            },
        )
        self.assertEqual(len(stored_keys["originals"]), 1)
        self.assertEqual(len(stored_keys["revisions"]), 1)
        physical_objects = set((self.root / "job-objects").glob("*.object"))
        expected_objects = {
            self.object_store.path_for(key)
            for key in stored_keys["originals"] + stored_keys["revisions"]
        }
        self.assertEqual(physical_objects, expected_objects)

    def test_same_length_original_corruption_after_render_is_held_without_publish(self) -> None:
        renderer = StubRenderer(self.render_root, mutate_original=True)
        result = self._worker(renderer).run_one(self.scope, self.capability, request_id="corrupt-original")
        self.assertEqual(result.state, "held_for_review")
        self.assertEqual(result.error_code, "pinned_original_lost_requires_explicit_action")
        self.assertEqual(self._revision_count(), 0)

    def test_deterministic_source_decode_failure_parks_after_one_attempt(self) -> None:
        renderer = BrokenAudioRenderer()
        result = self._worker(renderer).run_one(
            self.scope, self.capability, request_id="broken-mp3-once",
        )
        self.assertEqual((result.state, result.error_code),
                         ("held_for_review", "source-audio-decode-failed"))
        self.assertEqual(renderer.render_count, 1)
        self.assertEqual(self._revision_count(), 0)
        intent = self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, scope, _snapshot: connection.execute(
                "SELECT i.state,l.attempt FROM feed_intents i JOIN feed_leases l USING(owner_id,project_id,feed_id,epoch,episode_id,intent_id) "
                "WHERE i.owner_id=? AND i.project_id=? AND i.feed_id=? AND i.epoch=? AND i.episode_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], result.episode_id),
            ).fetchone(),
        )
        self.assertEqual((intent["state"], intent["attempt"]), ("held_for_review", 1))

    def test_duplicate_run_while_rendering_is_dropped_before_second_execution(self) -> None:
        entered, release = threading.Event(), threading.Event()
        renderer = StubRenderer(self.render_root, entered=entered, release=release)
        worker = self._worker(renderer)
        result_holder: list[object] = []
        thread = threading.Thread(target=lambda: result_holder.append(
            worker.run_one(self.scope, self.capability, request_id="same-render")))
        thread.start()
        self.assertTrue(entered.wait(timeout=3))
        duplicate = worker.run_one(self.scope, self.capability, request_id="same-render")
        release.set()
        thread.join(timeout=3)
        self.assertFalse(thread.is_alive())
        self.assertEqual(duplicate.state, "already_running")
        self.assertEqual(renderer.render_count, 1)
        self.assertEqual(result_holder[0].state, "complete")
        self.assertEqual(self._revision_count(), 1)

    def test_manual_prepare_of_eligible_undecided_episode_can_publish(self) -> None:
        episode_id = self.feed["episodes"][0].episode_id

        def reset_to_undecided(connection, scope, snapshot):
            records = copy.deepcopy(snapshot["records"])
            episode = next(row["episode"] for row in records
                           if row["kind"] == "episode" and row["id"] == episode_id)
            episode["decision"] = "undecided"
            updated = make_snapshot(scope, records)
            self.harness.store.replace_active_snapshot(connection, scope, snapshot["digest"], updated)
            connection.execute(
                "UPDATE feed_catalog SET decision='undecided',decision_source='manual',lifecycle='present',intent_id=NULL "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], episode_id),
            )
            connection.execute(
                "UPDATE feed_intents SET state='superseded' WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=? AND intent_kind='automatic' AND state='queued'",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], episode_id),
            )

        self.harness.store.with_active_scope_transaction(self.scope, reset_to_undecided)
        decision = FeedDecisions(store=self.harness.store, clock=self.harness.clock).prepare_manually(
            self.scope, episode_id=episode_id, operation_id="manual-undecided",
        )
        self.assertTrue(decision.queued)
        renderer = StubRenderer(self.render_root)
        result = self._worker(renderer).run_one(
            self.scope, self.capability, request_id="manual-undecided-worker",
        )
        self.assertEqual(result.state, "complete")
        self.assertEqual(result.episode_id, episode_id)

    def test_prepared_object_keys_are_isolated_by_scope(self) -> None:
        template = self.scope
        keys = {
            _revision_object_key(dict(template, feedID=f"feed-{index}"), "rev-same-bytes")
            for index in range(5)
        }
        self.assertEqual(len(keys), 5)


if __name__ == "__main__":
    unittest.main(verbosity=2)
