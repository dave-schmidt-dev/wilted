"""Canonical device signatures and signed Int64 range bounds."""

from __future__ import annotations

import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from Server.keys import KeyRejected, verify_ed25519
from Server.proof import DeviceProof, ProofRejected, SYNTHETIC_ORIGIN, body_digest, canonical_range
from Server.tests.interop_request import raw_public_key


class ProofTests(unittest.TestCase):
    def test_range_requires_canonical_unsigned_signed_int64_endpoints(self) -> None:
        self.assertEqual(canonical_range("bytes=0-0"), "bytes=0-0")
        self.assertEqual(canonical_range("bytes=9223372036854775807-9223372036854775807"),
                         "bytes=9223372036854775807-9223372036854775807")
        for value in (42, "bytes=01-2", "bytes=2-1", "bytes=0-1048576", "bytes=-1-2",
                      "bytes=9223372036854775808-9223372036854775808", "bytes=" + "9" * 5000 + "-1",
                      "bytes=0-1,bytes=2-3", "bytes=0-0 "):
            with self.subTest(value_type=type(value).__name__), self.assertRaises(ProofRejected):
                canonical_range(value)

    def test_crypto_signature_covers_scope_route_origin_body_and_range(self) -> None:
        scope = {"ownerID": "owner", "projectID": "project", "producerID": "mac",
                 "feedID": "feed", "epoch": 7}
        key = Ed25519PrivateKey.generate()
        body = b'{"operation":"status"}'
        unsigned = DeviceProof("device", scope["ownerID"], scope["projectID"], scope["producerID"],
                               scope["feedID"], scope["epoch"], "POST", SYNTHETIC_ORIGIN,
                               "/v1/preparation/status", body_digest(body), "bytes=12-12",
                               "A" * 43, 1234567890, 1, "A" * 86)
        signature = key.sign(unsigned.signing_bytes())
        verify_ed25519(raw_public_key(key), unsigned.signing_bytes(), signature)
        with self.assertRaises(KeyRejected):
            verify_ed25519(raw_public_key(key), unsigned.signing_bytes() + b"tampered", signature)


if __name__ == "__main__":
    unittest.main(verbosity=2)
