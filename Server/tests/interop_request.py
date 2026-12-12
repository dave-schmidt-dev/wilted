"""In-memory signing helpers for server authorization unit tests."""

from __future__ import annotations

import base64
import json
import os
import time
from dataclasses import replace
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from Server.auth_fixture import SyntheticIssuer
from Server.devices import encode_public_key
from Server.ingress import IngressRequest
from Server.proof import DeviceProof, SYNTHETIC_ORIGIN, body_digest, canonical_json
from Server.tokens import SyntheticTokenVerifier


FIXTURE = Path(__file__).parent / "fixtures" / "authority.json"


def authority_values() -> dict[str, Any]:
    """Return the public synthetic authority fixture used by all test clients."""
    return json.loads(FIXTURE.read_text(encoding="utf-8"))


def raw_public_key(private_key: Ed25519PrivateKey) -> bytes:
    """Return a generated Ed25519 public key in raw wire form."""
    return private_key.public_key().public_bytes(
        encoding=serialization.Encoding.Raw, format=serialization.PublicFormat.Raw,
    )


def b64url(data: bytes) -> str:
    """Encode test protocol bytes without padding."""
    return base64.urlsafe_b64encode(data).decode("ascii").rstrip("=")


class SignedTestClient:
    """Produce one signed, in-memory request without logging its credentials."""

    def __init__(self, *, device_id: str = "mac-fixture-owner", principal: str = "wilted-mac-app",
                 scope: dict[str, Any] | None = None, issuer: SyntheticIssuer | None = None,
                 private_key: Ed25519PrivateKey | None = None) -> None:
        values = authority_values()
        self.scope = scope or values["snapshot"]["scope"]
        self.device_id = device_id
        self.principal = principal
        self.issuer = issuer or SyntheticIssuer()
        self.private_key = private_key or Ed25519PrivateKey.generate()
        self.token = self.issuer.issue(subject=self.scope["ownerID"], project_id=self.scope["projectID"],
                                       principal=principal, expires_at=int(time.time()) + 600)

    @property
    def public_key(self) -> bytes:
        return raw_public_key(self.private_key)

    def request(self, *, path: str = "/v1/preparation/status", body: dict[str, Any] | None = None,
                now: int | None = None, expires_at: int | None = None,
                origin: str = SYNTHETIC_ORIGIN, signed_path: str | None = None,
                byte_range: str = "-", token: str | None = None,
                device_id: str | None = None, content_type: str = "application/json",
                extra_headers: tuple[tuple[str, str], ...] = ()) -> IngressRequest:
        """Build a request whose signature can be varied independently in tests."""
        clock = int(time.time()) if now is None else now
        request_body = ({"protocolVersion": 1, "operation": "status", "scope": self.scope}
                        if body is None else body)
        encoded_body = canonical_json(request_body)
        selected_device = self.device_id if device_id is None else device_id
        unsigned = DeviceProof(
            selected_device, self.scope["ownerID"], self.scope["projectID"], self.scope["producerID"],
            self.scope["feedID"], self.scope["epoch"], "POST", origin,
            path if signed_path is None else signed_path, body_digest(encoded_body), byte_range,
            b64url(os.urandom(32)), clock + 30 if expires_at is None else expires_at,
            1, "A" * 86,
        )
        signature = self.private_key.sign(unsigned.signing_bytes())
        proof = replace(unsigned, signature=b64url(signature))
        proof_header = b64url(canonical_json({**proof.unsigned_wire(), "signature": proof.signature}))
        headers = (
            ("authorization", "Bearer " + (self.token if token is None else token)),
            ("content-type", content_type),
            ("x-wilted-device-id", selected_device),
            ("x-wilted-proof", proof_header),
        ) + extra_headers
        return IngressRequest("POST", origin, path, headers, encoded_body)


def service_verifier(issuer: SyntheticIssuer) -> SyntheticTokenVerifier:
    """Build the configured verifier from an ephemeral issuer public key."""
    return SyntheticTokenVerifier(issuer.public_key)


def encoded_public_key(private_key: Ed25519PrivateKey) -> str:
    """Return a generated public enrollment key in canonical base64url form."""
    return encode_public_key(raw_public_key(private_key))
