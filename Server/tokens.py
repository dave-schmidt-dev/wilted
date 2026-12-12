"""Strict verifier for the isolated synthetic issuer token format."""

from __future__ import annotations

import base64
import json
import re
from typing import Any

from Server.issuer import IdentityClaims, IdentityRejected, SYNTHETIC_AUDIENCE, SYNTHETIC_ISSUER
from Server.keys import KeyRejected, verify_ed25519


_B64URL = re.compile(r"[A-Za-z0-9_-]+\Z")
MAX_TOKEN_LENGTH = 8192


def _pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise IdentityRejected("invalid_identity")
        result[key] = value
    return result


def _decode(segment: str) -> bytes:
    if not _B64URL.fullmatch(segment):
        raise IdentityRejected("invalid_identity")
    try:
        return base64.urlsafe_b64decode(segment + "=" * (-len(segment) % 4))
    except ValueError as error:
        raise IdentityRejected("invalid_identity") from error


class SyntheticTokenVerifier:
    """Verify test-issued Ed25519 tokens against an explicitly configured key."""

    def __init__(self, public_key: bytes, *, audience: str = SYNTHETIC_AUDIENCE,
                 issuer: str = SYNTHETIC_ISSUER) -> None:
        if len(public_key) != 32:
            raise ValueError("synthetic issuer key must be Ed25519")
        self._public_key = bytes(public_key)
        self._audience = audience
        self._issuer = issuer

    def verify(self, token: str, *, now: int) -> IdentityClaims:
        if not isinstance(token, str) or not token or len(token) > MAX_TOKEN_LENGTH:
            raise IdentityRejected("invalid_identity")
        parts = token.split(".")
        if len(parts) != 3 or parts[0] != "v1":
            raise IdentityRejected("invalid_identity")
        payload_bytes = _decode(parts[1])
        signature = _decode(parts[2])
        try:
            verify_ed25519(self._public_key, b"wilted-identity-v1." + parts[1].encode("ascii"), signature)
            claims = json.loads(payload_bytes, object_pairs_hook=_pairs,
                                parse_constant=lambda _value: (_ for _ in ()).throw(IdentityRejected("invalid_identity")))
        except (UnicodeDecodeError, json.JSONDecodeError, KeyRejected, TypeError) as error:
            raise IdentityRejected("invalid_identity") from error
        if not isinstance(claims, dict) or set(claims) != {"iss", "sub", "projectID", "principal", "aud", "exp"}:
            raise IdentityRejected("invalid_identity")
        if (claims["iss"] != self._issuer or claims["aud"] != self._audience
                or not isinstance(claims["sub"], str) or not isinstance(claims["projectID"], str)
                or not isinstance(claims["principal"], str) or type(claims["exp"]) is not int
                or claims["exp"] <= now or claims["exp"] > now + 3600):
            raise IdentityRejected("invalid_identity")
        return IdentityClaims(claims["sub"], claims["projectID"], claims["principal"],
                              claims["aud"], claims["exp"])
