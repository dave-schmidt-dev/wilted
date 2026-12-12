"""Audited Ed25519 verification used for device and synthetic issuer proofs."""

from __future__ import annotations

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey


class KeyRejected(ValueError):
    """A public key or signature is malformed or invalid."""


def verify_ed25519(public_key: bytes, message: bytes, signature: bytes) -> None:
    """Verify one Ed25519 signature without accepting alternate algorithms."""
    if len(public_key) != 32 or len(signature) != 64:
        raise KeyRejected("invalid_signature")
    try:
        Ed25519PublicKey.from_public_bytes(public_key).verify(signature, message)
    except (InvalidSignature, ValueError) as error:
        raise KeyRejected("invalid_signature") from error
