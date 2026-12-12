"""Snapshot and scope validation for the local authority wire contract."""

from __future__ import annotations

import copy
import json
import unittest
from pathlib import Path

from Server.authority_snapshot import SnapshotError, make_snapshot, rebind_snapshot, validate_snapshot


FIXTURE = Path(__file__).parent / "fixtures" / "authority.json"


def fixture() -> dict:
    return json.loads(FIXTURE.read_text(encoding="utf-8"))


def rehash(snapshot: dict) -> None:
    body = {key: value for key, value in snapshot.items() if key != "digest"}
    from Server.authority_snapshot import digest

    snapshot["digest"] = digest(body)


class AuthoritySnapshotTests(unittest.TestCase):
    def test_shared_snapshot_and_empty_feed_round_trip(self) -> None:
        values = fixture()
        self.assertEqual(validate_snapshot(values["snapshot"]), values["snapshot"])
        self.assertEqual(validate_snapshot(values["emptyFeedSnapshot"]), values["emptyFeedSnapshot"])
        rebound = rebind_snapshot(values["snapshot"], values["activeScope"])
        self.assertEqual(rebound["scope"], values["activeScope"])
        self.assertEqual(rebound["records"], values["snapshot"]["records"])

    def test_personal_history_is_not_in_snapshot_wire_bytes(self) -> None:
        snapshot = fixture()["snapshot"]
        encoded = json.dumps(snapshot, sort_keys=True).lower()
        for field in ("finished", "retired", "removed", "completionreason", "removalreason", "title", "listenedseconds"):
            self.assertNotIn(field, encoded)

    def test_recomputed_digest_does_not_hide_missing_duplicate_member(self) -> None:
        snapshot = copy.deepcopy(fixture()["snapshot"])
        snapshot["records"] = [row for row in snapshot["records"] if row["id"] != "episode-b"]
        snapshot["recordCount"] = len(snapshot["records"])
        rehash(snapshot)
        with self.assertRaises(SnapshotError):
            validate_snapshot(snapshot)

    def test_closed_schema_rejects_old_versions_bad_cursor_and_unbounded_policy(self) -> None:
        base = fixture()["snapshot"]
        old = copy.deepcopy(base)
        old["schemaVersion"] = 0
        rehash(old)
        with self.assertRaises(SnapshotError):
            validate_snapshot(old)
        historic = copy.deepcopy(base)
        cursor = next(row for row in historic["records"] if row["kind"] == "cursor")
        cursor["cursor"]["admission"] = "backfill"
        rehash(historic)
        with self.assertRaises(SnapshotError):
            validate_snapshot(historic)
        policy = copy.deepcopy(base)
        policy_row = next(row for row in policy["records"] if row["kind"] == "policy")
        policy_row["policy"]["timezone"] = "x" * 1024
        rehash(policy)
        with self.assertRaises(SnapshotError):
            validate_snapshot(policy)

    def test_scope_epoch_and_order_are_bound_into_digest(self) -> None:
        values = fixture()
        snapshot = copy.deepcopy(values["snapshot"])
        with self.assertRaises(SnapshotError):
            validate_snapshot(snapshot, values["activeScope"])
        wrong_epoch = dict(snapshot["scope"], epoch=2**63)
        snapshot["scope"] = wrong_epoch
        rehash(snapshot)
        with self.assertRaises(SnapshotError):
            validate_snapshot(snapshot)
        snapshot = copy.deepcopy(values["snapshot"])
        snapshot["records"].reverse()
        rehash(snapshot)
        with self.assertRaises(SnapshotError):
            validate_snapshot(snapshot)

    def test_duplicate_members_must_be_self_referencing_and_canonical(self) -> None:
        snapshot = copy.deepcopy(fixture()["snapshot"])
        row = next(row for row in snapshot["records"] if row["id"] == "episode-a")
        row["episode"]["duplicateMembers"] = ["episode-b", "episode-a"]
        rehash(snapshot)
        with self.assertRaises(SnapshotError):
            validate_snapshot(snapshot)

    def test_make_snapshot_rejects_duplicate_record_ids(self) -> None:
        values = fixture()
        rows = values["snapshot"]["records"]
        with self.assertRaises(SnapshotError):
            make_snapshot(values["snapshot"]["scope"], rows + [rows[0]])


if __name__ == "__main__":
    unittest.main()
