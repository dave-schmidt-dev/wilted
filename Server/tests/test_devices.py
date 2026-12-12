"""Owner-approved device enrollment, rotation, and revocation tests."""

from __future__ import annotations

import json
import contextlib
import tempfile
import unittest
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from Server.api import APIService
from Server.authority_store import SQLiteAuthorityStore
from Server.auth_fixture import SyntheticIssuer
from Server.devices import IOS_LISTENER, MAC_OWNER, encode_public_key
from Server.tests.interop_request import SignedTestClient, authority_values, raw_public_key, service_verifier


class DeviceAuthorizationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-device-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-devices"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        self.scope = authority_values()["snapshot"]["scope"]
        self.store.register_local_scope(self.scope)
        self.issuer = SyntheticIssuer()
        self.mac = SignedTestClient(scope=self.scope, issuer=self.issuer)
        self.store.provision_synthetic_device(device_id=self.mac.device_id,
                                              owner_id=self.scope["ownerID"],
                                              project_id=self.scope["projectID"],
                                              public_key=self.mac.public_key, role=MAC_OWNER)
        self.service = APIService(self.store, service_verifier(self.issuer),
                                  project_id=self.scope["projectID"])

    def tearDown(self) -> None:
        self.parent.cleanup()

    def _device_request(self, client: SignedTestClient, path: str, body: dict) -> object:
        return self.service.handle(client.request(path=path, body={"scope": self.scope, **body}))

    def test_mac_approval_enrolls_distinct_listener_key_and_listener_is_read_only(self) -> None:
        phone_key = Ed25519PrivateKey.generate()
        enrolled = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": "phone-fixture-listener", "publicKey": encode_public_key(raw_public_key(phone_key)),
            "role": IOS_LISTENER,
        })
        self.assertEqual(enrolled.status, 200)
        self.assertTrue(json.loads(enrolled.body)["accepted"])
        phone = SignedTestClient(device_id="phone-fixture-listener", principal="wilted-ios-app",
                                 scope=self.scope, issuer=self.issuer, private_key=phone_key)
        self.assertEqual(self.service.handle(phone.request()).status, 200)
        refused = self._device_request(phone, "/v1/devices/enroll", {
            "deviceID": "another-phone", "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
            "role": IOS_LISTENER,
        })
        self.assertEqual(refused.status, 401)

    def test_rotation_revokes_old_key_and_revocation_overrides_live_token(self) -> None:
        replacement = Ed25519PrivateKey.generate()
        rotated = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": self.mac.device_id, "publicKey": encode_public_key(raw_public_key(replacement)),
            "role": MAC_OWNER,
        })
        self.assertTrue(json.loads(rotated.body)["accepted"])
        self.assertEqual(self.service.handle(self.mac.request()).status, 401)
        updated = SignedTestClient(device_id=self.mac.device_id, principal="wilted-mac-app",
                                  scope=self.scope, issuer=self.issuer, private_key=replacement)
        self.assertEqual(self.service.handle(updated.request()).status, 200)
        phone_key = Ed25519PrivateKey.generate()
        enrolled = self._device_request(updated, "/v1/devices/enroll", {
            "deviceID": "phone-to-revoke", "publicKey": encode_public_key(raw_public_key(phone_key)),
            "role": IOS_LISTENER,
        })
        self.assertTrue(json.loads(enrolled.body)["accepted"])
        phone = SignedTestClient(device_id="phone-to-revoke", principal="wilted-ios-app",
                                 scope=self.scope, issuer=self.issuer, private_key=phone_key)
        self.assertEqual(self.service.handle(phone.request()).status, 200)
        revoked = self._device_request(updated, "/v1/devices/revoke", {"deviceID": "phone-to-revoke"})
        self.assertTrue(json.loads(revoked.body)["accepted"])
        self.assertEqual(self.service.handle(phone.request()).status, 401)

    def test_role_escalation_revoked_id_reuse_and_duplicate_keys_are_denied(self) -> None:
        phone_key = Ed25519PrivateKey.generate()
        enrolled = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": "phone-fixture", "publicKey": encode_public_key(raw_public_key(phone_key)),
            "role": IOS_LISTENER,
        })
        self.assertTrue(json.loads(enrolled.body)["accepted"])
        elevated = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": "phone-fixture", "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
            "role": MAC_OWNER,
        })
        self.assertFalse(json.loads(elevated.body)["accepted"])
        duplicate = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": "second-phone", "publicKey": encode_public_key(raw_public_key(phone_key)),
            "role": IOS_LISTENER,
        })
        self.assertFalse(json.loads(duplicate.body)["accepted"])
        revoked = self._device_request(self.mac, "/v1/devices/revoke", {"deviceID": "phone-fixture"})
        self.assertTrue(json.loads(revoked.body)["accepted"])
        reused = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": "phone-fixture", "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
            "role": IOS_LISTENER,
        })
        self.assertFalse(json.loads(reused.body)["accepted"])

    def test_enrollment_cannot_rebind_another_owner_device(self) -> None:
        other_key = Ed25519PrivateKey.generate()
        self.store.provision_synthetic_device(device_id="other-owner-device", owner_id="other-owner",
                                              project_id=self.scope["projectID"],
                                              public_key=raw_public_key(other_key), role=IOS_LISTENER)
        result = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": "other-owner-device", "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
            "role": IOS_LISTENER,
        })
        self.assertEqual(result.status, 200)
        self.assertFalse(json.loads(result.body)["accepted"])
        with contextlib.closing(self.store._connect()) as connection:
            row = connection.execute(
                "SELECT owner_id FROM device_keys WHERE device_id=?", ("other-owner-device",)
            ).fetchone()
        self.assertEqual(row["owner_id"], "other-owner")

    def test_owner_can_revoke_listeners_during_both_frozen_transfers(self) -> None:
        fixture = authority_values()
        snapshot = fixture["snapshot"]
        transfer_id = "transfer-frozen-revoke"
        journal_id = "journal-frozen-revoke"

        cloud_listener_key = Ed25519PrivateKey.generate()
        cloud_listener_id = "listener-frozen-cloud"
        self.assertTrue(json.loads(self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": cloud_listener_id,
            "publicKey": encode_public_key(raw_public_key(cloud_listener_key)),
            "role": IOS_LISTENER,
        }).body)["accepted"])
        cloud_listener = SignedTestClient(device_id=cloud_listener_id, principal="wilted-ios-app",
                                          scope=self.scope, issuer=self.issuer, private_key=cloud_listener_key)
        begin = self.mac.request(path="/v1/preparation/begin-opt-in", body={
            "protocolVersion": 1, "operation": "beginOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2, "transferID": transfer_id,
            "snapshot": snapshot,
        })
        self.assertEqual(self.service.handle(begin).status, 200)
        self.assertEqual(self.service.handle(cloud_listener.request()).status, 200)

        wrong_producer_scope = dict(self.scope, producerID="another-producer")
        wrong_producer = SignedTestClient(scope=wrong_producer_scope, issuer=self.issuer,
                                          private_key=self.mac.private_key)
        denied = self.service.handle(wrong_producer.request(path="/v1/devices/revoke", body={
            "scope": wrong_producer_scope, "deviceID": cloud_listener_id,
        }))
        self.assertEqual(denied.status, 401)
        self.assertEqual(self.service.handle(cloud_listener.request()).status, 200)

        denied_enrollment = self._device_request(self.mac, "/v1/devices/enroll", {
            "deviceID": "listener-during-freeze",
            "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
            "role": IOS_LISTENER,
        })
        self.assertEqual(denied_enrollment.status, 401)
        denied_owner_revoke = self._device_request(self.mac, "/v1/devices/revoke", {
            "deviceID": self.mac.device_id,
        })
        self.assertEqual(denied_owner_revoke.status, 401)
        self.assertTrue(json.loads(self.service.handle(self.mac.request()).body)["accepted"])

        revoked_cloud = self._device_request(self.mac, "/v1/devices/revoke", {"deviceID": cloud_listener_id})
        self.assertTrue(json.loads(revoked_cloud.body)["accepted"])
        self.assertEqual(self.service.handle(cloud_listener.request()).status, 401)

        activation = self.mac.request(path="/v1/preparation/activate-opt-in", body={
            "protocolVersion": 1, "operation": "activateOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2, "transferID": transfer_id,
            "snapshotDigest": snapshot["digest"], "snapshotCount": snapshot["recordCount"],
        })
        activated = self.service.handle(activation)
        self.assertEqual(activated.status, 200)
        active_scope = json.loads(activated.body)["state"]["scope"]
        active_mac = SignedTestClient(scope=active_scope, issuer=self.issuer,
                                      private_key=self.mac.private_key)

        local_listener_key = Ed25519PrivateKey.generate()
        local_listener_id = "listener-frozen-local"
        self.assertTrue(json.loads(self.service.handle(active_mac.request(
            path="/v1/devices/enroll",
            body={"scope": active_scope, "deviceID": local_listener_id,
                  "publicKey": encode_public_key(raw_public_key(local_listener_key)), "role": IOS_LISTENER},
        )).body)["accepted"])
        local_listener = SignedTestClient(device_id=local_listener_id, principal="wilted-ios-app",
                                           scope=active_scope, issuer=self.issuer, private_key=local_listener_key)
        begin_return = active_mac.request(path="/v1/preparation/begin-return", body={
            "protocolVersion": 1, "operation": "beginReturn", "scope": active_scope,
            "journalID": journal_id, "journalGeneration": 4, "transferID": transfer_id,
        })
        self.assertEqual(self.service.handle(begin_return).status, 200)
        self.assertEqual(self.service.handle(local_listener.request()).status, 200)

        wrong_active_scope = dict(active_scope, producerID="another-producer")
        wrong_active_owner = SignedTestClient(scope=wrong_active_scope, issuer=self.issuer,
                                              private_key=self.mac.private_key)
        denied = self.service.handle(wrong_active_owner.request(path="/v1/devices/revoke", body={
            "scope": wrong_active_scope, "deviceID": local_listener_id,
        }))
        self.assertEqual(denied.status, 401)
        stale_owner = SignedTestClient(scope=self.scope, issuer=self.issuer,
                                       private_key=self.mac.private_key)
        denied = self.service.handle(stale_owner.request(path="/v1/devices/revoke", body={
            "scope": self.scope, "deviceID": local_listener_id,
        }))
        self.assertEqual(denied.status, 401)
        self.assertEqual(self.service.handle(local_listener.request()).status, 200)

        denied_enrollment = self.service.handle(active_mac.request(path="/v1/devices/enroll", body={
            "scope": active_scope, "deviceID": "listener-during-local-freeze",
            "publicKey": encode_public_key(raw_public_key(Ed25519PrivateKey.generate())),
            "role": IOS_LISTENER,
        }))
        self.assertEqual(denied_enrollment.status, 401)
        denied_owner_revoke = self.service.handle(active_mac.request(path="/v1/devices/revoke", body={
            "scope": active_scope, "deviceID": active_mac.device_id,
        }))
        self.assertEqual(denied_owner_revoke.status, 401)

        revoked_local = self.service.handle(active_mac.request(path="/v1/devices/revoke", body={
            "scope": active_scope, "deviceID": local_listener_id,
        }))
        self.assertEqual(revoked_local.status, 200)
        self.assertTrue(json.loads(revoked_local.body)["accepted"])
        self.assertEqual(self.service.handle(local_listener.request()).status, 401)


if __name__ == "__main__":
    unittest.main(verbosity=2)
