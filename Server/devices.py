"""Device-role policy and transactional enrollment helpers."""

from __future__ import annotations

import base64
import re
import sqlite3
from dataclasses import dataclass
from typing import Any


MAC_OWNER = "mac-owner"
IOS_LISTENER = "ios-listener"
SCHEDULER = "scheduler"
API = "api"
WORKER = "worker"
DEVICE_ROLES = {MAC_OWNER, IOS_LISTENER}
_IDENTITY = re.compile(r"[A-Za-z0-9._:-]{1,128}\Z")
_B64URL = re.compile(r"[A-Za-z0-9_-]{43}\Z")


class DeviceRejected(ValueError):
    """Device ownership, role, key, or lifecycle check failed."""


@dataclass(frozen=True, slots=True)
class DeviceRecord:
    device_id: str
    owner_id: str
    project_id: str
    public_key: bytes
    role: str
    key_version: int
    revoked_at: int | None


def decode_public_key(value: Any) -> bytes:
    """Decode a canonical 32-byte Ed25519 public key."""
    if not isinstance(value, str) or not _B64URL.fullmatch(value):
        raise DeviceRejected("invalid_device")
    try:
        decoded = base64.urlsafe_b64decode(value + "=")
    except ValueError as error:
        raise DeviceRejected("invalid_device") from error
    if (len(decoded) != 32
            or base64.urlsafe_b64encode(decoded).decode("ascii").rstrip("=") != value):
        raise DeviceRejected("invalid_device")
    return decoded


def encode_public_key(value: bytes) -> str:
    """Encode a public key for the canonical enrollment request body."""
    if len(value) != 32:
        raise DeviceRejected("invalid_device")
    return base64.urlsafe_b64encode(value).decode("ascii").rstrip("=")


def lookup_device(connection: sqlite3.Connection, device_id: str) -> DeviceRecord | None:
    """Read the current public device record inside the caller's transaction."""
    row = connection.execute(
        "SELECT device_id,owner_id,project_id,public_key,role,key_version,revoked_at "
        "FROM device_keys WHERE device_id=?", (device_id,),
    ).fetchone()
    if row is None:
        return None
    return DeviceRecord(row["device_id"], row["owner_id"], row["project_id"],
                        bytes(row["public_key"]), row["role"], row["key_version"],
                        row["revoked_at"])


def enroll(connection: sqlite3.Connection, *, owner_id: str, project_id: str,
           body: dict[str, Any], now: int) -> None:
    """Enroll or rotate one device after the dispatcher verified Mac approval."""
    if not isinstance(body, dict) or set(body) != {"deviceID", "publicKey", "role"}:
        raise DeviceRejected("invalid_device")
    device_id, role = body["deviceID"], body["role"]
    if (not isinstance(device_id, str) or not _IDENTITY.fullmatch(device_id)
            or role not in DEVICE_ROLES):
        raise DeviceRejected("invalid_device")
    key = decode_public_key(body["publicKey"])
    prior = lookup_device(connection, device_id)
    if prior is not None and (prior.owner_id != owner_id or prior.project_id != project_id):
        raise DeviceRejected("wrong_owner")
    if prior is not None:
        if prior.revoked_at is not None:
            raise DeviceRejected("revoked_device_id")
        if prior.role != role:
            raise DeviceRejected("role_change_denied")
        if prior.public_key == key:
            return
    historical = connection.execute(
        "SELECT device_id,revoked_at FROM device_key_history WHERE public_key=?", (key,)
    ).fetchone()
    if historical is not None:
        raise DeviceRejected("duplicate_device_key")
    version = 1 if prior is None else prior.key_version + 1
    if prior is not None:
        connection.execute(
            "UPDATE device_key_history SET revoked_at=? WHERE public_key=? AND revoked_at IS NULL",
            (now, prior.public_key),
        )
    connection.execute(
        "INSERT INTO device_keys(device_id,owner_id,project_id,public_key,role,key_version,revoked_at,updated_at) "
        "VALUES(?,?,?,?,?,?,NULL,?) ON CONFLICT(device_id) DO UPDATE SET "
        "public_key=excluded.public_key,role=excluded.role,key_version=excluded.key_version,"
        "revoked_at=NULL,updated_at=excluded.updated_at",
        (device_id, owner_id, project_id, key, role, version, now),
    )
    connection.execute(
        "INSERT INTO device_key_history(public_key,device_id,created_at,revoked_at) VALUES(?,?,?,NULL)",
        (key, device_id, now),
    )


def revoke(connection: sqlite3.Connection, *, owner_id: str, project_id: str,
           body: dict[str, Any], now: int) -> None:
    """Revoke a device immediately, including its still-unexpired token."""
    if not isinstance(body, dict) or set(body) != {"deviceID"}:
        raise DeviceRejected("invalid_device")
    device_id = body["deviceID"]
    if not isinstance(device_id, str) or not _IDENTITY.fullmatch(device_id):
        raise DeviceRejected("invalid_device")
    target = lookup_device(connection, device_id)
    if target is None or target.owner_id != owner_id or target.project_id != project_id:
        raise DeviceRejected("unknown_device")
    if target.role == MAC_OWNER:
        owners = connection.execute(
            "SELECT COUNT(*) AS count FROM device_keys WHERE owner_id=? AND project_id=? "
            "AND role=? AND revoked_at IS NULL",
            (owner_id, project_id, MAC_OWNER),
        ).fetchone()["count"]
        if owners <= 1:
            raise DeviceRejected("last_owner_device")
    cursor = connection.execute(
        "UPDATE device_keys SET revoked_at=?,updated_at=? "
        "WHERE device_id=? AND owner_id=? AND project_id=? AND revoked_at IS NULL",
        (now, now, device_id, owner_id, project_id),
    )
    if cursor.rowcount != 1:
        raise DeviceRejected("unknown_device")
    connection.execute(
        "UPDATE device_key_history SET revoked_at=? WHERE device_id=? AND revoked_at IS NULL",
        (now, device_id),
    )


def require_role(device: DeviceRecord, allowed: frozenset[str]) -> None:
    """Reject revoked or under-scoped device roles."""
    if device.revoked_at is not None or device.role not in allowed:
        raise DeviceRejected("device_not_authorized")
