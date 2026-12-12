"""Transactional identity, device-proof, scope, and replay authorization."""

from __future__ import annotations

import sqlite3
import time
from dataclasses import dataclass
from typing import Any

from Server.devices import DeviceRecord, DeviceRejected, lookup_device, require_role
from Server.issuer import IdentityClaims, IdentityRejected
from Server.keys import KeyRejected, verify_ed25519
from Server.proof import DeviceProof, ProofRejected, body_digest


class AuthorizationRejected(ValueError):
    """Request was not authorized; details are deliberately non-sensitive."""


@dataclass(frozen=True, slots=True)
class RequestBinding:
    method: str
    origin: str
    route: str
    body: bytes
    byte_range: str
    principal: str
    role_principals: frozenset[tuple[str, str]]
    expected_project_id: str


def authorize_in_transaction(connection: sqlite3.Connection, *, proof: DeviceProof,
                              claims: IdentityClaims, scope: dict[str, Any],
                              binding: RequestBinding, now: int) -> DeviceRecord:
    """Verify current token, device, signed request and unused nonce atomically."""
    try:
        if claims.audience != "wilted-cloud-synthetic-v1" or claims.project_id != binding.expected_project_id:
            raise AuthorizationRejected("identity_scope")
        if claims.principal not in {principal for _role, principal in binding.role_principals}:
            raise AuthorizationRejected("identity_principal")
        if claims.subject != scope["ownerID"] or claims.project_id != scope["projectID"]:
            raise AuthorizationRejected("identity_scope")
        if claims.expires_at <= now or claims.expires_at > now + 3600:
            raise AuthorizationRejected("identity_expired")
        if (proof.method != binding.method or proof.origin != binding.origin or proof.route != binding.route
                or proof.body_sha256 != body_digest(binding.body) or proof.byte_range != binding.byte_range):
            raise AuthorizationRejected("proof_binding")
        if (proof.owner_id != scope["ownerID"] or proof.project_id != scope["projectID"]
                or proof.producer_id != scope["producerID"] or proof.feed_id != scope["feedID"]
                or proof.epoch != scope["epoch"]):
            raise AuthorizationRejected("proof_scope")
        if proof.expires_at <= now or proof.expires_at > now + 60:
            raise AuthorizationRejected("proof_expired")
        device = lookup_device(connection, proof.device_id)
        if device is None or device.revoked_at is not None:
            raise AuthorizationRejected("device_revoked")
        if (device.owner_id != claims.subject or device.project_id != claims.project_id
                or (device.role, claims.principal) not in binding.role_principals):
            raise AuthorizationRejected("device_scope")
        verify_ed25519(device.public_key, proof.signing_bytes(), proof.signature_bytes())
        connection.execute("DELETE FROM request_nonces WHERE expires_at<?", (now,))
        connection.execute(
            "INSERT INTO request_nonces(device_id,nonce,expires_at) VALUES(?,?,?)",
            (proof.device_id, proof.nonce, proof.expires_at),
        )
        return device
    except (sqlite3.IntegrityError, DeviceRejected, IdentityRejected, KeyRejected, ProofRejected) as error:
        raise AuthorizationRejected("request_rejected") from error
    except sqlite3.Error as error:
        raise AuthorizationRejected("authorization_unavailable") from error


def unix_time() -> int:
    """Return wall clock seconds for token and proof expiry checks."""
    return int(time.time())
