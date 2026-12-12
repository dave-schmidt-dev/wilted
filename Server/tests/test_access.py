"""Authentication, proof binding, nonce persistence, and owner isolation tests."""

from __future__ import annotations

import json
import contextlib
import tempfile
import time
import unittest
from dataclasses import replace
from pathlib import Path

from Server.api import APIService
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.auth_fixture import SyntheticIssuer
from Server.devices import IOS_LISTENER, encode_public_key
from Server.tests.interop_request import SignedTestClient, authority_values, raw_public_key, service_verifier
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey


class AccessBoundaryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-auth-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-access"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        self.scope = authority_values()["snapshot"]["scope"]
        self.store.register_local_scope(self.scope)
        self.issuer = SyntheticIssuer()
        self.client = SignedTestClient(scope=self.scope, issuer=self.issuer)
        self.store.provision_synthetic_device(device_id=self.client.device_id,
                                              owner_id=self.scope["ownerID"],
                                              project_id=self.scope["projectID"],
                                              public_key=self.client.public_key, role="mac-owner")
        self.service = APIService(self.store, service_verifier(self.issuer),
                                  project_id=self.scope["projectID"])

    def tearDown(self) -> None:
        self.parent.cleanup()

    def test_valid_device_proof_reads_only_authorized_status(self) -> None:
        result = self.service.handle(self.client.request())
        self.assertEqual(result.status, 200)
        reply = json.loads(result.body)
        self.assertTrue(reply["accepted"])
        self.assertEqual(reply["state"]["scope"], self.scope)

    def test_signed_token_must_match_audience_subject_project_and_principal(self) -> None:
        wrong_audience = self.issuer.issue(subject=self.scope["ownerID"], project_id=self.scope["projectID"],
                                           principal="wilted-mac-app", audience="other-audience")
        wrong_subject = self.issuer.issue(subject="another-owner", project_id=self.scope["projectID"],
                                          principal="wilted-mac-app")
        wrong_project = self.issuer.issue(subject=self.scope["ownerID"], project_id="other-project",
                                          principal="wilted-mac-app")
        wrong_principal = self.issuer.issue(subject=self.scope["ownerID"], project_id=self.scope["projectID"],
                                            principal="wilted-worker")
        for token in ("not-a-token", wrong_audience, wrong_subject, wrong_project, wrong_principal):
            with self.subTest(token="invalid identity"):
                result = self.service.handle(self.client.request(token=token))
                self.assertEqual(result.status, 401)
                self.assertNotIn(token.encode(), result.body)

    def test_proof_rejects_wrong_origin_route_expiry_and_device_key(self) -> None:
        request = self.client.request()
        wrong_origin = self.service.handle(replace(request, origin="https://other.synthetic.invalid"))
        wrong_route = self.service.handle(self.client.request(signed_path="/v1/preparation/activate-opt-in"))
        expired = self.service.handle(self.client.request(expires_at=int(time.time()) - 1))
        wrong_key_client = SignedTestClient(scope=self.scope, issuer=self.issuer)
        wrong_key = self.service.handle(wrong_key_client.request(device_id=self.client.device_id))
        for response in (wrong_origin, wrong_route, expired, wrong_key):
            self.assertEqual(response.status, 401)
            self.assertNotIn(b"signature", response.body)

    def test_replay_is_denied_after_first_use_and_after_store_restart(self) -> None:
        request = self.client.request()
        self.assertEqual(self.service.handle(request).status, 200)
        self.assertEqual(self.service.handle(request).status, 401)
        reopened = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        restarted = APIService(reopened, service_verifier(self.issuer), project_id=self.scope["projectID"])
        self.assertEqual(restarted.handle(request).status, 401)

    def test_device_role_and_identity_principal_are_a_coupled_pair(self) -> None:
        listener_key = Ed25519PrivateKey.generate()
        self.store.provision_synthetic_device(device_id="fixture-listener", owner_id=self.scope["ownerID"],
                                              project_id=self.scope["projectID"],
                                              public_key=raw_public_key(listener_key), role=IOS_LISTENER)
        mac_token_with_listener_key = SignedTestClient(device_id="fixture-listener", principal="wilted-mac-app",
                                                       scope=self.scope, issuer=self.issuer, private_key=listener_key)
        ios_token_with_owner_key = SignedTestClient(device_id=self.client.device_id, principal="wilted-ios-app",
                                                    scope=self.scope, issuer=self.issuer,
                                                    private_key=self.client.private_key)
        self.assertEqual(self.service.handle(mac_token_with_listener_key.request()).status, 401)
        self.assertEqual(self.service.handle(ios_token_with_owner_key.request()).status, 401)

    def test_token_expiry_is_checked_again_inside_the_store_transaction(self) -> None:
        self.client.token = self.issuer.issue(subject=self.scope["ownerID"], project_id=self.scope["projectID"],
                                              principal="wilted-mac-app", expires_at=101)
        moments = iter((100, 101))
        service = APIService(self.store, service_verifier(self.issuer),
                             project_id=self.scope["projectID"], clock=lambda: next(moments))
        self.assertEqual(service.handle(self.client.request(now=100)).status, 401)

    def test_device_routes_require_registered_producer_feed_and_current_epoch(self) -> None:
        wrong_scopes = (
            dict(self.scope, producerID="another-producer"),
            dict(self.scope, feedID="unknown-feed"),
            dict(self.scope, epoch=1),
        )
        for scope in wrong_scopes:
            client = SignedTestClient(scope=scope, issuer=self.issuer, private_key=self.client.private_key)
            body = {"scope": scope, "deviceID": "attacker-enrollment",
                    "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
                    "role": "ios-listener"}
            response = self.service.handle(client.request(path="/v1/devices/enroll", body=body))
            self.assertEqual(response.status, 401)
        with contextlib.closing(self.store._connect()) as connection:
            count = connection.execute(
                "SELECT COUNT(*) AS count FROM device_keys WHERE device_id=?", ("attacker-enrollment",)
            ).fetchone()["count"]
        self.assertEqual(count, 0)

    def test_bad_identity_stops_before_authority_dispatch(self) -> None:
        calls = 0

        def counted(*_args, **_kwargs):
            nonlocal calls
            calls += 1
            raise AssertionError("unauthenticated request reached authority state")

        self.store.handle_authorized = counted  # type: ignore[method-assign]
        response = self.service.handle(self.client.request(token="invalid"))
        self.assertEqual(response.status, 401)
        self.assertEqual(calls, 0)

    def test_conflicted_activation_consumes_nonce_before_state_can_make_it_valid(self) -> None:
        values = authority_values()
        snapshot = values["snapshot"]
        transfer_id = "transfer-replay-fixture"
        journal_id = "journal-replay-fixture"
        activation_body = {
            "protocolVersion": 1, "operation": "activateOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2, "transferID": transfer_id,
            "snapshotDigest": snapshot["digest"], "snapshotCount": snapshot["recordCount"],
        }
        activation = self.client.request(path="/v1/preparation/activate-opt-in", body=activation_body)
        self.assertEqual(self.service.handle(activation).status, 409)

        begin = self.client.request(path="/v1/preparation/begin-opt-in", body={
            "protocolVersion": 1, "operation": "beginOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2, "transferID": transfer_id,
            "snapshot": snapshot,
        })
        self.assertEqual(self.service.handle(begin).status, 200)
        self.assertEqual(self.service.handle(activation).status, 401)

        with contextlib.closing(self.store._connect()) as connection:
            state = connection.execute(
                "SELECT phase,epoch FROM authority WHERE owner_id=? AND project_id=? AND feed_id=?",
                (self.scope["ownerID"], self.scope["projectID"], self.scope["feedID"]),
            ).fetchone()
            nonce_count = connection.execute("SELECT COUNT(*) AS count FROM request_nonces").fetchone()["count"]
        self.assertEqual((state["phase"], state["epoch"]), ("frozenToCloud", 0))
        self.assertEqual(nonce_count, 2)

    def test_conflicted_future_epoch_enrollment_consumes_nonce(self) -> None:
        values = authority_values()
        snapshot = values["snapshot"]
        transfer_id = "transfer-enrollment-fixture"
        journal_id = "journal-enrollment-fixture"
        future_scope = dict(self.scope, epoch=1)
        future_client = SignedTestClient(scope=future_scope, issuer=self.issuer,
                                         private_key=self.client.private_key)
        body = {
            "scope": future_scope,
            "deviceID": "future-epoch-listener",
            "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
            "role": IOS_LISTENER,
        }
        enrollment = future_client.request(path="/v1/devices/enroll", body=body)
        self.assertEqual(self.service.handle(enrollment).status, 401)

        begin = self.client.request(path="/v1/preparation/begin-opt-in", body={
            "protocolVersion": 1, "operation": "beginOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2, "transferID": transfer_id,
            "snapshot": snapshot,
        })
        self.assertEqual(self.service.handle(begin).status, 200)
        activate = self.client.request(path="/v1/preparation/activate-opt-in", body={
            "protocolVersion": 1, "operation": "activateOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2, "transferID": transfer_id,
            "snapshotDigest": snapshot["digest"], "snapshotCount": snapshot["recordCount"],
        })
        self.assertEqual(self.service.handle(activate).status, 200)
        self.assertEqual(self.service.handle(enrollment).status, 401)

        with contextlib.closing(self.store._connect()) as connection:
            device = connection.execute(
                "SELECT 1 FROM device_keys WHERE device_id=?", ("future-epoch-listener",)
            ).fetchone()
            nonce_count = connection.execute("SELECT COUNT(*) AS count FROM request_nonces").fetchone()["count"]
        self.assertIsNone(device)
        self.assertEqual(nonce_count, 3)

    def test_business_savepoint_rolls_back_partial_write_but_commits_nonce(self) -> None:
        original_dispatch = self.store._dispatch

        def partial_write(connection, request, scope, operation):
            connection.execute(
                "UPDATE authority SET phase='frozenToCloud' WHERE owner_id=? AND project_id=? AND feed_id=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"]),
            )
            raise AuthorityRejected("transfer_conflict")

        self.store._dispatch = partial_write  # type: ignore[method-assign]
        request = self.client.request()
        self.assertEqual(self.service.handle(request).status, 409)
        self.store._dispatch = original_dispatch  # type: ignore[method-assign]
        self.assertEqual(self.service.handle(request).status, 401)

        with contextlib.closing(self.store._connect()) as connection:
            state = connection.execute(
                "SELECT phase FROM authority WHERE owner_id=? AND project_id=? AND feed_id=?",
                (self.scope["ownerID"], self.scope["projectID"], self.scope["feedID"]),
            ).fetchone()
            nonce_count = connection.execute("SELECT COUNT(*) AS count FROM request_nonces").fetchone()["count"]
        self.assertEqual(state["phase"], "local")
        self.assertEqual(nonce_count, 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
