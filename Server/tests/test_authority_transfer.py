"""Durable, process-restart-safe authority transfer and publication fencing."""

from __future__ import annotations

import copy
import tempfile
import unittest
from pathlib import Path

from Server.authority import handle_request
from Server.authority_snapshot import MAX_RECORD_BYTES, SnapshotError, canonical_bytes, digest, make_snapshot
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.tests.test_authority import fixture


class AuthorityTransferTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-authority-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-store"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        self.values = fixture()
        self.local = self.values["snapshot"]["scope"]
        self.snapshot = self.values["snapshot"]
        self.journal = "00000000-0000-4000-8000-000000000001"
        self.transfer = "transfer-a"
        self.store.register_local_scope(self.local)

    def tearDown(self) -> None:
        self.parent.cleanup()

    def _request(self, operation: str, scope: dict, **fields: object) -> dict:
        return handle_request(self.store, {"protocolVersion": 1, "operation": operation, "scope": scope, **fields})

    def _activate(self) -> dict:
        begun = self._request("beginOptIn", self.local, journalID=self.journal, journalGeneration=2,
                              transferID=self.transfer, snapshot=self.snapshot)
        self.assertTrue(begun["accepted"])
        activated = self._request("activateOptIn", self.local, journalID=self.journal, journalGeneration=2,
                                  transferID=self.transfer, snapshotDigest=self.snapshot["digest"],
                                  snapshotCount=self.snapshot["recordCount"])
        self.assertTrue(activated["accepted"])
        return activated["state"]

    def test_full_opt_in_claim_publish_restart_handback_and_replays(self) -> None:
        active = self._activate()
        scope = active["scope"]
        # Replaying both transfer requests returns the already committed state.
        self.assertTrue(self._request("beginOptIn", self.local, journalID=self.journal, journalGeneration=2,
                                     transferID=self.transfer, snapshot=self.snapshot)["accepted"])
        self.assertTrue(self._request("activateOptIn", self.local, journalID=self.journal, journalGeneration=2,
                                     transferID=self.transfer, snapshotDigest=self.snapshot["digest"],
                                     snapshotCount=self.snapshot["recordCount"])["accepted"])
        claim = self._request("claim", scope, claimID="claim-a", episodeID="episode-b", intentID="intent-a")
        self.assertTrue(claim["accepted"])
        self.assertEqual(claim["claimToken"], "claim-a")  # identifier, not a bearer credential
        restarted = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        self.store = restarted
        published = self._request("publish", scope, claimID="claim-a", claimToken="claim-a", revisionID="rev-synthetic-1")
        self.assertTrue(published["accepted"])
        self.assertTrue(self._request("publish", scope, claimID="claim-a", claimToken="claim-a", revisionID="rev-synthetic-1")["accepted"])
        self.assertFalse(self._request("publish", scope, claimID="claim-a", claimToken="claim-a", revisionID="rev-other")["accepted"])
        self.assertTrue(self._request("claim", scope, claimID="claim-a", episodeID="episode-b", intentID="intent-a")["accepted"])
        self.assertFalse(self._request("claim", scope, claimID="claim-other", episodeID="episode-b", intentID="intent-other")["accepted"])
        latest = self._request("status", scope)["state"]
        self.assertEqual(latest["snapshotDigest"], active["snapshotDigest"])
        returned = self._request("beginReturn", scope, journalID=self.journal, journalGeneration=4,
                                 transferID=self.transfer)
        self.assertTrue(returned["accepted"])
        self.assertEqual(returned["state"]["phase"], "frozenToLocal")
        self.assertNotEqual(returned["snapshot"]["digest"], latest["snapshotDigest"])
        published_row = next(row for row in returned["snapshot"]["records"]
                             if row["kind"] == "episode" and row["id"] == "episode-b")
        self.assertEqual(published_row["episode"]["preparedRevisionID"], "rev-synthetic-1")
        # The transfer replay still sees the frozen snapshot after restart.
        self.assertTrue(self._request("beginReturn", scope, journalID=self.journal, journalGeneration=4,
                                     transferID=self.transfer)["accepted"])
        frozen_claim = self._request("claim", scope, claimID="claim-b", episodeID="episode-c", intentID="intent-b")
        self.assertFalse(frozen_claim["accepted"])
        self.assertEqual(frozen_claim["errorCode"], "stale_epoch")
        local_snapshot = returned["snapshot"]
        local = self._request("finishReturn", scope, journalID=self.journal, journalGeneration=5,
                              transferID=self.transfer, snapshot=local_snapshot)
        self.assertTrue(local["accepted"])
        self.assertEqual(local["state"]["scope"]["epoch"], 2)
        replay = self._request("finishReturn", scope, journalID=self.journal, journalGeneration=5,
                               transferID=self.transfer, snapshot=local_snapshot)
        self.assertTrue(replay["accepted"])
        self.assertEqual(replay["state"], local["state"])
        stale_publish = self._request("publish", scope, claimID="claim-a", claimToken="claim-a", revisionID="rev-old")
        self.assertFalse(stale_publish["accepted"])

    def test_only_one_producer_can_claim_and_old_or_unknown_scopes_deny(self) -> None:
        active = self._activate()["scope"]
        intruder = dict(active, producerID="mac-fixture-b")
        claim = self._request("claim", intruder, claimID="claim-b", episodeID="episode-c", intentID="i")
        self.assertFalse(claim["accepted"])
        self.assertEqual(claim["errorCode"], "wrong_scope")
        stale = dict(active, epoch=0)
        status = self._request("status", stale)
        self.assertFalse(status["accepted"])
        self.assertEqual(status["errorCode"], "stale_epoch")
        unknown = dict(active, ownerID="unknown-owner")
        self.assertFalse(self._request("status", unknown)["accepted"])

    def test_duplicate_claim_and_publication_recheck_current_authority(self) -> None:
        active = self._activate()["scope"]
        claim = self._request("claim", active, claimID="claim-a", episodeID="episode-b", intentID="intent-a")
        self.assertTrue(claim["accepted"])
        self.assertEqual(self._request("claim", active, claimID="claim-a", episodeID="episode-b", intentID="intent-a")["claimToken"], "claim-a")
        self.assertFalse(self._request("claim", active, claimID="claim-x", episodeID="episode-b", intentID="intent-a")["accepted"])
        self.assertTrue(self._request("beginReturn", active, journalID=self.journal, journalGeneration=4, transferID=self.transfer)["accepted"])
        self.assertFalse(self._request("publish", active, claimID="claim-a", claimToken="claim-a", revisionID="rev-synthetic-1")["accepted"])

    def test_abandoned_claim_intent_conflict_is_typed_after_store_restart(self) -> None:
        active = self._activate()["scope"]
        first = self._request("claim", active, claimID="claim-abandoned", episodeID="episode-b",
                              intentID="intent-abandoned")
        self.assertTrue(first["accepted"])
        abandoned = self._request("abandonClaim", active, claimID="claim-abandoned",
                                   claimToken="claim-abandoned")
        self.assertTrue(abandoned["accepted"])

        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        same_id = self._request("claim", active, claimID="claim-abandoned", episodeID="episode-b",
                                intentID="intent-abandoned")
        self.assertFalse(same_id["accepted"])
        self.assertEqual(same_id["errorCode"], "stale_claim")
        with self.assertRaises(AuthorityRejected) as denied:
            self.store.handle({"protocolVersion": 1, "operation": "claim", "scope": active,
                               "claimID": "claim-retry", "episodeID": "episode-b",
                               "intentID": "intent-abandoned"})
        self.assertEqual(str(denied.exception), "claim_exists")

        later_intent = self._request("claim", active, claimID="claim-later-intent", episodeID="episode-b",
                                     intentID="intent-later")
        self.assertTrue(later_intent["accepted"])

    def _replace_live_episode(self, scope: dict, episode_id: str, **changes: object) -> dict:
        def replace(connection, active_scope, current):
            records = copy.deepcopy(current["records"])
            record = next(row for row in records if row["kind"] == "episode" and row["id"] == episode_id)
            record["episode"].update(changes)
            replacement = make_snapshot(active_scope, records)
            return self.store.replace_active_snapshot(connection, active_scope, current["digest"], replacement)

        return self.store.with_active_scope_transaction(scope, replace)

    def _reset_live_episode(self, scope: dict, episode_id: str, baseline: dict) -> dict:
        def replace(connection, active_scope, current):
            records = copy.deepcopy(current["records"])
            record = next(row for row in records if row["kind"] == "episode" and row["id"] == episode_id)
            record["episode"] = copy.deepcopy(baseline)
            replacement = make_snapshot(active_scope, records)
            return self.store.replace_active_snapshot(connection, active_scope, current["digest"], replacement)

        return self.store.with_active_scope_transaction(scope, replace)

    def test_claim_and_publish_recheck_live_eligibility_and_duplicate_state(self) -> None:
        active = self._activate()["scope"]
        baseline = next(row["episode"] for row in self.snapshot["records"]
                        if row["kind"] == "episode" and row["id"] == "episode-b")
        stale_states = (
            {"eligibility": "excluded"},
            {"decision": "skip"},
            {"duplicateState": "held", "duplicateMembers": ["episode-a", "episode-b"]},
            {"preparedRevisionID": "rev-already-prepared"},
            {"duplicateState": "same", "duplicateMembers": ["episode-a", "episode-b"]},
        )
        for index, changes in enumerate(stale_states):
            with self.subTest(changes=changes):
                self._replace_live_episode(active, "episode-b", **changes)
                claim_id = f"claim-stale-{index}"
                claimed = self._request("claim", active, claimID=claim_id, episodeID="episode-b", intentID=f"intent-{index}")
                self.assertFalse(claimed["accepted"])
                self._reset_live_episode(active, "episode-b", baseline)

        for index, changes in enumerate(stale_states[:4]):
            claim_id = f"claim-before-change-{index}"
            fresh_claim = self._request("claim", active, claimID=claim_id, episodeID="episode-b",
                                         intentID=f"intent-before-change-{index}")
            self.assertTrue(fresh_claim["accepted"], fresh_claim)
            self._replace_live_episode(active, "episode-b", **changes)
            result = self._request("publish", active, claimID=claim_id, claimToken=claim_id,
                                   revisionID=f"rev-stale-{index}")
            self.assertFalse(result["accepted"], changes)
            self.assertEqual(result["errorCode"], "episode_not_admitted")
            abandoned = self._request("abandonClaim", active, claimID=claim_id, claimToken=claim_id)
            self.assertTrue(abandoned["accepted"])
            self.assertTrue(self._request("abandonClaim", active, claimID=claim_id, claimToken=claim_id)["accepted"])
            self._reset_live_episode(active, "episode-b", baseline)

        # Prepared and same-as rows cannot start a fresh job. Different
        # intents cannot double-claim one item.
        self.assertFalse(self._request("claim", active, claimID="prepared-c", episodeID="episode-c", intentID="fresh")["accepted"])
        self.assertFalse(self._request("claim", active, claimID="same-d", episodeID="episode-d", intentID="fresh")["accepted"])
        first = self._request("claim", active, claimID="claim-one", episodeID="episode-b", intentID="intent-one")
        self.assertTrue(first["accepted"])
        second = self._request("claim", active, claimID="claim-two", episodeID="episode-b", intentID="intent-two")
        self.assertFalse(second["accepted"])
        self.assertTrue(self._request("abandonClaim", active, claimID="claim-one", claimToken="claim-one")["accepted"])
        self.assertTrue(self._request("claim", active, claimID="claim-three", episodeID="episode-b", intentID="intent-three")["accepted"])

    def test_worker_transaction_rechecks_active_scope_and_cas_snapshot(self) -> None:
        active = self._activate()["scope"]

        def commit_worker_state(connection, scope, current):
            connection.execute("CREATE TABLE worker_leases (lease_id TEXT PRIMARY KEY)")
            connection.execute("INSERT INTO worker_leases(lease_id) VALUES(?)", ("lease-synthetic",))
            records = [dict(record) for record in current["records"]]
            for record in records:
                if record["kind"] == "episode" and record["id"] == "episode-c":
                    record["episode"] = dict(record["episode"], preparedRevisionID="rev-synthetic-2")
            replacement = make_snapshot(scope, records)
            return self.store.replace_active_snapshot(connection, scope, current["digest"], replacement)

        updated = self.store.with_active_scope_transaction(active, commit_worker_state)
        self.assertEqual(updated["scope"], active)
        self.assertNotEqual(updated["digest"], self.snapshot["digest"])
        baseline = self._request("status", active)["state"]
        self.assertEqual(baseline["snapshotDigest"], self._activate()["snapshotDigest"])
        self.assertTrue(self._request("beginReturn", active, journalID=self.journal,
                                      journalGeneration=4, transferID=self.transfer)["accepted"])
        with self.assertRaises(AuthorityRejected):
            self.store.with_active_scope_transaction(active, lambda *_: None)

    def test_oversized_live_replacement_rolls_back_and_smaller_replacement_succeeds(self) -> None:
        active = self._activate()["scope"]
        episodes = []
        for index in range(2_000):
            prefix = f"episode-{index:04d}-"
            identity = prefix + "x" * (500 - len(prefix))
            episodes.append({
                "id": identity,
                "kind": "episode",
                "episode": {
                    "episodeID": identity,
                    "fingerprint": "sha256:" + "0" * 64,
                    "eligibility": "eligible",
                    "decision": "undecided",
                    "duplicateState": "none",
                    "duplicateMembers": [],
                },
            })
        records = sorted(episodes + [
            {"id": "feed-cursor", "kind": "cursor", "cursor": {"sequence": 0, "admission": "incremental"}},
            {"id": "feed-policy", "kind": "policy", "policy": {
                "autoKeep": False, "autoDownload": False, "autoPrepare": False,
                "removeAds": False, "timezone": "UTC",
            }},
        ], key=lambda record: record["id"])
        self.assertGreater(len(canonical_bytes(records)), MAX_RECORD_BYTES)
        oversized_body = {"schemaVersion": 1, "scope": active, "complete": True,
                          "records": records, "recordCount": len(records)}
        oversized = dict(oversized_body, digest=digest(oversized_body))
        before = self.store.with_active_scope_transaction(active, lambda _connection, _scope, current: current)

        def replace_large(connection, scope, current):
            return self.store.replace_active_snapshot(connection, scope, current["digest"], oversized)

        with self.assertRaises(SnapshotError):
            self.store.with_active_scope_transaction(active, replace_large)
        after_rejection = self.store.with_active_scope_transaction(active, lambda _connection, _scope, current: current)
        self.assertEqual(after_rejection["digest"], before["digest"])

        def replace_small(connection, scope, current):
            smaller_records = copy.deepcopy(current["records"])
            row = next(record for record in smaller_records
                       if record["kind"] == "episode" and record["id"] == "episode-a")
            row["episode"]["preparedRevisionID"] = "rev-small-live-update"
            replacement = make_snapshot(scope, smaller_records)
            return self.store.replace_active_snapshot(connection, scope, current["digest"], replacement)

        accepted = self.store.with_active_scope_transaction(active, replace_small)
        self.assertNotEqual(accepted["digest"], before["digest"])
        self.assertLess(len(canonical_bytes(accepted["records"])), MAX_RECORD_BYTES)

    def test_no_implicit_backfill_changed_epoch_wrong_snapshot_and_malformed_request(self) -> None:
        modified = copy.deepcopy(self.snapshot)
        modified["records"] = [r for r in modified["records"] if r["id"] != "episode-b"]
        modified["recordCount"] = len(modified["records"])
        from Server.authority_snapshot import digest

        modified["digest"] = digest({k: v for k, v in modified.items() if k != "digest"})
        rejected = self._request("beginOptIn", self.local, journalID=self.journal, journalGeneration=2,
                                 transferID=self.transfer, snapshot=modified)
        self.assertFalse(rejected["accepted"])
        self.assertEqual(rejected["errorCode"], "invalid_snapshot")
        stale = self._request("status", dict(self.local, epoch=1))
        self.assertFalse(stale["accepted"])
        self.assertEqual(stale["errorCode"], "stale_epoch")
        extra = handle_request(self.store, {"protocolVersion": 1, "operation": "status", "scope": self.local, "finished": True})
        self.assertFalse(extra["accepted"])

    def test_synthetic_store_requires_explicit_marked_temp_root(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wilted-authority-test-unmarked-") as unmarked:
            with self.assertRaises(AuthorityRejected):
                SQLiteAuthorityStore.for_synthetic_test_directory(Path(unmarked))


if __name__ == "__main__":
    unittest.main()
