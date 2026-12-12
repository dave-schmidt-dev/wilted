"""Synthetic crash, scope, integrity, and grace checks for artifact cleanup."""

from __future__ import annotations

import hashlib
import unittest
from datetime import timedelta
from pathlib import Path

from Server.cleanup import (ABANDONED_CANDIDATE_GRACE_MS, AbandonedArtifactCleaner,
                            CandidateRejected, PreparedArtifactRegistry, revision_object_key)
from Server.identity import derive_podcast_revision
from Server.objects import LocalSyntheticObjectStore
from Server.service_access import SERVICE_AUDIENCE
from Server.tests import test_lease


class ArtifactCleanupTests(unittest.TestCase):
    def setUp(self) -> None:
        self.harness = test_lease.LeaseTests()
        self.harness.setUp()
        self.addCleanup(self.harness.tearDown)
        self.feed = self.harness.feeds["one"]
        self.scope = self.feed["scope"]
        self.manager = self.feed["manager"]
        self.lease = self.manager.claim_next(self.scope, self.feed["capability"], request_id="cleanup-job")
        self.assertIsNotNone(self.lease)
        self.assertTrue(self.manager.begin_execution(self.lease, self.feed["capability"]))
        self.objects = LocalSyntheticObjectStore(self.harness.root / "cleanup-objects")
        self.registry = PreparedArtifactRegistry(
            store=self.harness.store, lease_manager=self.manager,
            service_access=self.feed["access"], clock=self.harness.clock,
        )
        self.prepared = b"synthetic prepared media"
        self.prepared_hash = hashlib.sha256(self.prepared).hexdigest()
        self.source_hash = "sha256:" + "a" * 64
        self.revision_id = derive_podcast_revision(self.lease.episode_id, "sha256:" + self.prepared_hash)
        self.object_key = revision_object_key(self.scope, self.revision_id)
        self.pipeline_revision = "synthetic-pipeline-v1"
        self.output_path = self.harness.root / "prepared-output.mp3"
        self.output_path.write_bytes(self.prepared)

    def _reserve(self) -> None:
        self.registry.reserve(
            self.lease, self.feed["capability"], revision_id=self.revision_id,
            object_key=self.object_key, content_hash=self.prepared_hash,
            byte_count=len(self.prepared), source_hash=self.source_hash,
            pipeline_revision=self.pipeline_revision,
        )

    def _fresh_capability(self):
        issuer, worker = self.feed["issuer"], self.feed["worker"]
        token = issuer.issue(subject=worker.subject, project_id=worker.project_id,
                             principal=worker.principal, audience=SERVICE_AUDIENCE,
                             expires_at=int(self.harness.clock().timestamp()) + 1800)
        return self.feed["access"].authorize_worker(token)

    def _upload_candidate(self) -> None:
        self._reserve()
        version = self.objects.put_generation_zero(self.object_key, self.output_path)
        self.registry.mark_uploaded(
            self.lease, self.feed["capability"], version=version,
            revision_id=self.revision_id, content_hash=self.prepared_hash,
            byte_count=len(self.prepared), source_hash=self.source_hash,
            pipeline_revision=self.pipeline_revision,
        )

    def _cleaner(self) -> AbandonedArtifactCleaner:
        return AbandonedArtifactCleaner(
            store=self.harness.store, object_store=self.objects,
            service_access=self.feed["access"], clock=self.harness.clock,
        )

    def _cancel_and_age(self) -> None:
        self.assertTrue(self.manager.cancel(
            self.scope, episode_id=self.lease.episode_id, intent_id=self.lease.intent_id))
        self.harness.clock.value += timedelta(milliseconds=ABANDONED_CANDIDATE_GRACE_MS + 1)

    def test_uploaded_candidate_recovers_after_restart_then_cleans_only_after_grace(self) -> None:
        original = self.objects.put_generation_zero("synthetic-original", self.output_path)
        self._reserve()
        first_upload = self.objects.put_generation_zero(self.object_key, self.output_path)
        self.assertTrue(self.objects.verify(original))

        # A new registry models restart after upload but before the uploaded receipt.
        restarted = PreparedArtifactRegistry(
            store=self.harness.store, lease_manager=self.manager,
            service_access=self.feed["access"], clock=self.harness.clock,
        )
        restarted.reserve(
            self.lease, self.feed["capability"], revision_id=self.revision_id,
            object_key=self.object_key, content_hash=self.prepared_hash,
            byte_count=len(self.prepared), source_hash=self.source_hash,
            pipeline_revision=self.pipeline_revision,
        )
        recovered = self.objects.put_generation_zero(self.object_key, self.output_path)
        self.assertEqual(recovered, first_upload)
        restarted.mark_uploaded(
            self.lease, self.feed["capability"], version=recovered,
            revision_id=self.revision_id, content_hash=self.prepared_hash,
            byte_count=len(self.prepared), source_hash=self.source_hash,
            pipeline_revision=self.pipeline_revision,
        )
        self._cancel_and_age()
        capability = self._fresh_capability()

        other_scope = self.harness.feeds["two"]["scope"]
        other_access = self.harness.feeds["two"]["access"]
        other_token = self.harness.feeds["two"]["issuer"].issue(
            subject=self.harness.feeds["two"]["worker"].subject,
            project_id=self.harness.feeds["two"]["worker"].project_id,
            principal=self.harness.feeds["two"]["worker"].principal,
            audience=SERVICE_AUDIENCE, expires_at=int(self.harness.clock().timestamp()) + 1800,
        )
        other_capability = other_access.authorize_worker(other_token)
        other_cleaner = AbandonedArtifactCleaner(
            store=self.harness.store, object_store=self.objects,
            service_access=other_access, clock=self.harness.clock,
        )
        self.assertEqual(other_cleaner.collect_abandoned(other_scope, other_capability).examined, 0)
        self.assertTrue(self.objects.verify(original))
        self.assertTrue(self.objects.path_for(self.object_key).exists())

        report = self._cleaner().collect_abandoned(self.scope, capability)
        self.assertEqual((report.examined, report.deleted, report.skipped), (1, 1, 0))
        self.assertFalse(self.objects.path_for(self.object_key).exists())
        self.assertTrue(self.objects.verify(original))

    def test_keeps_recent_or_referenced_candidate_and_never_deletes_damaged_bytes(self) -> None:
        self._reserve()
        version = self.objects.put_generation_zero(self.object_key, self.output_path)
        self.registry.mark_uploaded(
            self.lease, self.feed["capability"], version=version,
            revision_id=self.revision_id, content_hash=self.prepared_hash,
            byte_count=len(self.prepared), source_hash=self.source_hash,
            pipeline_revision=self.pipeline_revision,
        )
        self.manager.cancel(self.scope, episode_id=self.lease.episode_id, intent_id=self.lease.intent_id)
        cleaner = self._cleaner()
        self.assertEqual(cleaner.collect_abandoned(self.scope, self._fresh_capability()).examined, 0)
        self.assertTrue(self.objects.path_for(self.object_key).exists())

        self.harness.clock.value += timedelta(milliseconds=ABANDONED_CANDIDATE_GRACE_MS + 1)
        self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, _scope, _snapshot: connection.execute(
                "UPDATE feed_catalog SET prepared_revision_id=? WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=?",
                (self.revision_id, self.scope["ownerID"], self.scope["projectID"],
                 self.scope["feedID"], self.scope["epoch"], self.lease.episode_id),
            ),
        )
        report = cleaner.collect_abandoned(self.scope, self._fresh_capability())
        self.assertEqual((report.examined, report.deleted, report.skipped), (1, 0, 1))
        self.assertTrue(self.objects.path_for(self.object_key).exists())

    def test_skips_mixed_generation_or_content_and_only_releases_candidates(self) -> None:
        self._upload_candidate()
        self.manager.cancel(self.scope, episode_id=self.lease.episode_id, intent_id=self.lease.intent_id)
        path = self.objects.path_for(self.object_key)
        path.write_bytes(b"different synthetic bytes")
        self.harness.clock.value += timedelta(milliseconds=ABANDONED_CANDIDATE_GRACE_MS + 1)
        report = self._cleaner().collect_abandoned(self.scope, self._fresh_capability())
        self.assertEqual((report.examined, report.deleted, report.skipped), (1, 0, 1))
        self.assertEqual(path.read_bytes(), b"different synthetic bytes")

    def test_collection_rejects_other_scope_key_with_identical_bytes(self) -> None:
        self._upload_candidate()
        other_scope = dict(self.scope, feedID="other-feed")
        other_key = revision_object_key(other_scope, self.revision_id)
        other_version = self.objects.put_generation_zero(other_key, self.output_path)
        self.assertEqual(other_version.content_sha256, self.prepared_hash)
        self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, scope, _snapshot: connection.execute(
                "UPDATE feed_revision_candidates SET object_key=? WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND object_key=?",
                (other_key, scope["ownerID"], scope["projectID"], scope["feedID"],
                 scope["epoch"], self.object_key),
            ),
        )
        self.manager.cancel(self.scope, episode_id=self.lease.episode_id, intent_id=self.lease.intent_id)
        self.harness.clock.value += timedelta(milliseconds=ABANDONED_CANDIDATE_GRACE_MS + 1)
        report = self._cleaner().collect_abandoned(self.scope, self._fresh_capability())
        self.assertEqual((report.examined, report.deleted, report.skipped), (1, 0, 1))
        self.assertTrue(self.objects.path_for(other_key).exists())
        self.assertTrue(self.objects.path_for(self.object_key).exists())

    def test_collection_rejects_changed_revision_and_mixed_episode_identity(self) -> None:
        self._upload_candidate()
        other_episode = self.feed["episodes"][1].episode_id
        other_intent = self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, scope, _snapshot: connection.execute(
                "SELECT intent_id FROM feed_intents WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"], other_episode),
            ).fetchone()["intent_id"],
        )
        self.assertTrue(self.manager.cancel(self.scope, episode_id=other_episode, intent_id=other_intent))
        self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, scope, _snapshot: connection.execute(
                "UPDATE feed_revision_candidates SET episode_id=?,intent_id=? WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND object_key=?",
                (other_episode, other_intent, scope["ownerID"], scope["projectID"],
                 scope["feedID"], scope["epoch"], self.object_key),
            ),
        )
        self.harness.clock.value += timedelta(milliseconds=ABANDONED_CANDIDATE_GRACE_MS + 1)
        report = self._cleaner().collect_abandoned(self.scope, self._fresh_capability())
        self.assertEqual((report.examined, report.deleted, report.skipped), (1, 0, 1))
        self.assertTrue(self.objects.path_for(self.object_key).exists())

    def test_collection_rejects_revision_not_derived_from_candidate_bytes(self) -> None:
        self._upload_candidate()
        changed_revision = derive_podcast_revision(self.lease.episode_id, "sha256:" + "f" * 64)
        self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, scope, _snapshot: connection.execute(
                "UPDATE feed_revision_candidates SET revision_id=? WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND object_key=?",
                (changed_revision, scope["ownerID"], scope["projectID"], scope["feedID"],
                 scope["epoch"], self.object_key),
            ),
        )
        self.manager.cancel(self.scope, episode_id=self.lease.episode_id, intent_id=self.lease.intent_id)
        self.harness.clock.value += timedelta(milliseconds=ABANDONED_CANDIDATE_GRACE_MS + 1)
        report = self._cleaner().collect_abandoned(self.scope, self._fresh_capability())
        self.assertEqual((report.examined, report.deleted, report.skipped), (1, 0, 1))
        self.assertTrue(self.objects.path_for(self.object_key).exists())

    def test_collection_retains_candidate_when_catalog_identity_is_missing(self) -> None:
        self._upload_candidate()
        self.manager.cancel(self.scope, episode_id=self.lease.episode_id, intent_id=self.lease.intent_id)
        self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, scope, _snapshot: connection.execute(
                "DELETE FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"],
                 self.lease.episode_id),
            ),
        )
        self.harness.clock.value += timedelta(milliseconds=ABANDONED_CANDIDATE_GRACE_MS + 1)
        report = self._cleaner().collect_abandoned(self.scope, self._fresh_capability())
        self.assertEqual((report.examined, report.deleted, report.skipped), (1, 0, 1))
        self.assertTrue(self.objects.path_for(self.object_key).exists())

    def test_reservation_requires_episode_hash_and_scope_key_binding(self) -> None:
        other_scope = dict(self.scope, feedID="other-feed")
        other_key = revision_object_key(other_scope, self.revision_id)
        with self.assertRaisesRegex(CandidateRejected, "candidate_identity_mismatch"):
            self.registry.reserve(
                self.lease, self.feed["capability"], revision_id=self.revision_id,
                object_key=other_key, content_hash=self.prepared_hash,
                byte_count=len(self.prepared), source_hash=self.source_hash,
                pipeline_revision=self.pipeline_revision,
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
