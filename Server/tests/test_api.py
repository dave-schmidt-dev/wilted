"""Ingress validation rejects ambiguity before touching the authority ledger."""

from __future__ import annotations

import json
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path

from Server.api import APIService
from Server.authority_store import SQLiteAuthorityStore
from Server.auth_fixture import SyntheticIssuer
from Server.ingress import IngressRejected, parse_json
from Server.tests.interop_request import SignedTestClient, authority_values, service_verifier


class APIIngressTests(unittest.TestCase):
    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-api-parent-")
        self.root = Path(self.parent.name) / "wilted-authority-test-api"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        self.scope = authority_values()["snapshot"]["scope"]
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

    def test_duplicate_mixed_case_and_forwarding_headers_are_denied(self) -> None:
        valid = self.client.request()
        attacks = (
            replace(valid, headers=valid.headers + (("authorization", "Bearer duplicate"),)),
            replace(valid, headers=tuple(("Authorization" if key == "authorization" else key, value)
                                         for key, value in valid.headers)),
            replace(valid, headers=valid.headers + (("x-forwarded-host", "other.example"),)),
        )
        for request in attacks:
            self.assertEqual(self.service.handle(request).status, 401)

    def test_duplicate_json_nonfinite_excessive_depth_and_oversize_are_denied(self) -> None:
        for body in (b'{"operation":"status","operation":"publish"}', b'{"value":NaN}',
                     b"[" * 40 + b"0" + b"]" * 40, b" " * 2_000_001):
            with self.subTest(body_length=len(body)), self.assertRaises(IngressRejected):
                parse_json(body)
        valid = self.client.request()
        for body in (b'{"operation":"status","operation":"publish"}',
                     b'{"scope":null,"scope":null}', b'{"scope":NaN}'):
            self.assertEqual(self.service.handle(replace(valid, body=body)).status, 401)

    def test_route_query_ambiguity_and_hidden_worker_routes_are_denied(self) -> None:
        valid = self.client.request()
        self.assertEqual(self.service.handle(replace(valid, path=valid.path + "?feedID=other")).status, 401)
        for path in ("/v1/preparation/claim", "/v1/preparation/publish", "/v1/catalog", "/v1/media/range"):
            self.assertEqual(self.service.handle(replace(valid, path=path)).status, 401)

    def test_denial_has_no_current_authority_state(self) -> None:
        client = SignedTestClient(scope=dict(self.scope, producerID="unregistered-producer"),
                                  issuer=self.issuer, private_key=self.client.private_key)
        response = self.service.handle(client.request())
        self.assertEqual(response.status, 409)
        value = json.loads(response.body)
        self.assertNotIn("state", value)
        self.assertNotIn("snapshot", value)

    def test_unauthenticated_route_does_not_call_store_dispatch(self) -> None:
        calls = 0

        def counted(*_args, **_kwargs):
            nonlocal calls
            calls += 1
            raise AssertionError("invalid request reached protected store")

        self.store.handle_authorized = counted  # type: ignore[method-assign]
        valid = self.client.request()
        response = self.service.handle(replace(valid, path="/v1/catalog"))
        self.assertEqual(response.status, 401)
        self.assertEqual(calls, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
