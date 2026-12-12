"""Canonical device proof messages shared with the Swift client."""

from __future__ import annotations

import base64
import hashlib
import json
import re
from dataclasses import dataclass
from typing import Any


API_VERSION = 1
SYNTHETIC_ORIGIN = "https://cloud.synthetic.invalid"
MAX_RANGE_BYTES = 1024 * 1024
_TOKEN = re.compile(r"[A-Za-z0-9._:-]{1,512}\Z")
_NONCE = re.compile(r"[A-Za-z0-9_-]{22,86}\Z")
_B64URL = re.compile(r"[A-Za-z0-9_-]+\Z")


class ProofRejected(ValueError):
    """A request proof failed a closed validation check."""


def body_digest(body: bytes) -> str:
    """Return the lowercase SHA-256 digest used by both clients."""
    return hashlib.sha256(body).hexdigest()


def canonical_range(value: str | None) -> str:
    """Validate an inclusive single byte range and return its wire spelling."""
    if value is None:
        return "-"
    if not isinstance(value, str) or len(value) > 64:
        raise ProofRejected("invalid_range")
    match = re.fullmatch(r"bytes=(0|[1-9][0-9]*)-(0|[1-9][0-9]*)", value)
    if match is None:
        raise ProofRejected("invalid_range")
    start_text, end_text = match.groups()
    if len(start_text) > 19 or len(end_text) > 19:
        raise ProofRejected("invalid_range")
    start, end = int(start_text), int(end_text)
    if start >= 2**63 or end >= 2**63 or end < start or end - start + 1 > MAX_RANGE_BYTES:
        raise ProofRejected("invalid_range")
    return f"bytes={start}-{end}"


@dataclass(frozen=True, slots=True)
class DeviceProof:
    """Signed request fields; the signature is excluded from its own message."""

    device_id: str
    owner_id: str
    project_id: str
    producer_id: str
    feed_id: str
    epoch: int
    method: str
    origin: str
    route: str
    body_sha256: str
    byte_range: str
    nonce: str
    expires_at: int
    api_version: int
    signature: str

    @classmethod
    def from_wire(cls, value: Any) -> "DeviceProof":
        fields = {
            "deviceID", "ownerID", "projectID", "producerID", "feedID", "epoch",
            "method", "origin", "route", "bodySHA256", "range", "nonce",
            "expiresAt", "apiVersion", "signature",
        }
        if not isinstance(value, dict) or set(value) != fields:
            raise ProofRejected("invalid_proof")
        strings = ("deviceID", "ownerID", "projectID", "producerID", "feedID", "method",
                   "origin", "route", "bodySHA256", "range", "nonce", "signature")
        if any(not isinstance(value[name], str) for name in strings):
            raise ProofRejected("invalid_proof")
        if type(value["epoch"]) is not int or type(value["expiresAt"]) is not int or type(value["apiVersion"]) is not int:
            raise ProofRejected("invalid_proof")
        proof = cls(value["deviceID"], value["ownerID"], value["projectID"], value["producerID"],
                    value["feedID"], value["epoch"], value["method"], value["origin"],
                    value["route"], value["bodySHA256"], value["range"], value["nonce"],
                    value["expiresAt"], value["apiVersion"], value["signature"])
        proof.validate_shape()
        return proof

    def unsigned_wire(self) -> dict[str, Any]:
        """Return the closed canonical proof shape without its signature."""
        return {
            "apiVersion": self.api_version,
            "bodySHA256": self.body_sha256,
            "deviceID": self.device_id,
            "epoch": self.epoch,
            "expiresAt": self.expires_at,
            "feedID": self.feed_id,
            "method": self.method,
            "nonce": self.nonce,
            "origin": self.origin,
            "ownerID": self.owner_id,
            "projectID": self.project_id,
            "producerID": self.producer_id,
            "range": self.byte_range,
            "route": self.route,
        }

    def signing_bytes(self) -> bytes:
        """Create the newline-delimited message produced by Swift."""
        self.validate_shape()
        values = (
            "wilted-device-proof-v1", self.method, self.origin, self.route,
            self.body_sha256, self.byte_range, str(self.api_version), self.device_id,
            self.owner_id, self.project_id, self.producer_id, self.feed_id,
            str(self.epoch), self.nonce, str(self.expires_at),
        )
        return "\n".join(values).encode("utf-8")

    def validate_shape(self) -> None:
        for name in (self.device_id, self.owner_id, self.project_id, self.producer_id, self.feed_id):
            if not isinstance(name, str) or not _TOKEN.fullmatch(name):
                raise ProofRejected("invalid_proof")
        if (type(self.epoch) is not int or self.epoch < 0 or self.epoch >= 2**63
                or type(self.expires_at) is not int or self.expires_at < 0 or self.expires_at >= 2**63
                or type(self.api_version) is not int or self.api_version != API_VERSION):
            raise ProofRejected("invalid_proof")
        if self.method not in {"GET", "POST"} or self.origin != SYNTHETIC_ORIGIN:
            raise ProofRejected("invalid_proof")
        if not self.route.startswith("/v1/") or any(ch in self.route for ch in "?#\\\r\n"):
            raise ProofRejected("invalid_proof")
        if not re.fullmatch(r"[0-9a-f]{64}", self.body_sha256):
            raise ProofRejected("invalid_proof")
        canonical_range(self.byte_range if self.byte_range != "-" else None)
        if not _NONCE.fullmatch(self.nonce) or self.expires_at < 0:
            raise ProofRejected("invalid_proof")
        if len(self.signature) != 86 or not _B64URL.fullmatch(self.signature):
            raise ProofRejected("invalid_proof")

    def signature_bytes(self) -> bytes:
        """Decode an unpadded URL-safe Ed25519 signature."""
        self.validate_shape()
        try:
            decoded = base64.urlsafe_b64decode(self.signature + "=" * (-len(self.signature) % 4))
        except (ValueError, TypeError) as error:
            raise ProofRejected("invalid_proof") from error
        if len(decoded) != 64 or base64.urlsafe_b64encode(decoded).decode("ascii").rstrip("=") != self.signature:
            raise ProofRejected("invalid_proof")
        return decoded


def canonical_json(value: Any) -> bytes:
    """Serialize a protocol object with cross-language deterministic JSON."""
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"),
                      allow_nan=False).encode("utf-8")
