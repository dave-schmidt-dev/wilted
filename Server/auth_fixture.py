"""Ephemeral synthetic identity issuer for tests; keys are generated in memory."""

from __future__ import annotations

import base64
import json
import time
from typing import Any

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from Server.issuer import SYNTHETIC_AUDIENCE, SYNTHETIC_ISSUER


def _b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")


class SyntheticIssuer:
    """Generate short-lived test tokens without persisting private credentials."""

    def __init__(self) -> None:
        self._private_key = Ed25519PrivateKey.generate()

    @property
    def public_key(self) -> bytes:
        return self._private_key.public_key().public_bytes(
            encoding=serialization.Encoding.Raw,
            format=serialization.PublicFormat.Raw,
        )

    def issue(self, *, subject: str, project_id: str, principal: str,
              expires_at: int | None = None, audience: str = SYNTHETIC_AUDIENCE,
              issuer: str = SYNTHETIC_ISSUER) -> str:
        claims: dict[str, Any] = {
            "iss": issuer,
            "sub": subject,
            "projectID": project_id,
            "principal": principal,
            "aud": audience,
            "exp": expires_at if expires_at is not None else int(time.time()) + 120,
        }
        payload = json.dumps(claims, ensure_ascii=False, sort_keys=True,
                             separators=(",", ":"), allow_nan=False).encode("utf-8")
        segment = _b64url(payload)
        message = b"wilted-identity-v1." + segment.encode("ascii")
        return "v1." + segment + "." + _b64url(self._private_key.sign(message))
