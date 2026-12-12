"""Authenticated malformed snapshots fail closed before authority mutation."""

from __future__ import annotations

import copy
import contextlib
import tempfile
import unittest
from pathlib import Path

from Server.api import APIService
from Server.authority_snapshot import SnapshotError, validate_scope
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.auth_fixture import SyntheticIssuer
from Server.tests.interop_request import SignedTestClient, authority_values, service_verifier


class MalformedSignedSnapshotTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-snapshot-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-signed-snapshot"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        values = authority_values()
        self.scope = values["snapshot"]["scope"]
        self.snapshot = values["snapshot"]
        self.store.register_local_scope(self.scope)
        self.issuer = SyntheticIssuer()
        self.client = SignedTestClient(scope=self.scope, issuer=self.issuer)
        self.store.provision_synthetic_device(device_id=self.client.device_id,
                                              owner_id=self.scope["ownerID"], project_id=self.scope["projectID"],
                                              public_key=self.client.public_key, role="mac-owner")
        self.service = APIService(self.store, service_verifier(self.issuer),
                                  project_id=self.scope["projectID"])

    def tearDown(self) -> None:
        self.parent.cleanup()

    def test_unhashable_snapshot_fields_deny_without_state_or_nonce_mutation(self) -> None:
        mutations = (
            lambda snapshot: snapshot["records"][0].__setitem__("kind", []),
            lambda snapshot: snapshot["records"][0].__setitem__("kind", {}),
            lambda snapshot: next(row for row in snapshot["records"] if row["kind"] == "episode")["episode"].__setitem__("eligibility", {}),
            lambda snapshot: next(row for row in snapshot["records"] if row["kind"] == "episode")["episode"].__setitem__("decision", []),
            lambda snapshot: next(row for row in snapshot["records"] if row["kind"] == "episode")["episode"].__setitem__("duplicateState", []),
            lambda snapshot: next(row for row in snapshot["records"] if row["kind"] == "episode")["episode"].__setitem__("duplicateMembers", [{}]),
        )
        for mutate in mutations:
            snapshot = copy.deepcopy(self.snapshot)
            mutate(snapshot)
            request = {
                "protocolVersion": 1,
                "operation": "beginOptIn",
                "scope": self.scope,
                "journalID": "journal-synthetic",
                "journalGeneration": 2,
                "transferID": "transfer-synthetic",
                "snapshot": snapshot,
            }
            with self.subTest(field="malformed snapshot"):
                response = self.service.handle(self.client.request(
                    path="/v1/preparation/begin-opt-in", body=request
                ))
                self.assertEqual(response.status, 409)
                self.assertNotIn(b"snapshot", response.body)
                with contextlib.closing(self.store._connect()) as connection:
                    row = connection.execute(
                        "SELECT phase,journal_generation,transfer_id FROM authority "
                        "WHERE owner_id=? AND project_id=? AND feed_id=?",
                        (self.scope["ownerID"], self.scope["projectID"], self.scope["feedID"]),
                    ).fetchone()
                self.assertEqual((row["phase"], row["journal_generation"], row["transfer_id"]),
                                 ("local", 0, None))
        with contextlib.closing(self.store._connect()) as connection:
            nonce_count = connection.execute("SELECT COUNT(*) AS count FROM request_nonces").fetchone()["count"]
        self.assertEqual(nonce_count, 0)

    def test_scope_ids_match_the_signable_proof_alphabet_at_all_ingresses(self) -> None:
        invalid_values = ("", "owner with space", "producer/name", "épisode", "x" * 513)
        for field in ("ownerID", "projectID", "producerID", "feedID"):
            for invalid in invalid_values:
                with self.subTest(field=field, value_length=len(invalid)):
                    scope = dict(self.scope, **{field: invalid})
                    with self.assertRaises(SnapshotError):
                        validate_scope(scope)
                    with self.assertRaises(SnapshotError):
                        self.store.register_local_scope(scope)
                    with self.assertRaises(AuthorityRejected):
                        self.store.handle({"protocolVersion": 1, "operation": "status", "scope": scope})

            maximum = dict(self.scope, **{field: "x" * 512})
            self.assertEqual(validate_scope(maximum)[field], "x" * 512)


if __name__ == "__main__":
    unittest.main(verbosity=2)
