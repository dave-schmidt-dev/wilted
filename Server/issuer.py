"""Identity-token verifier boundary; production Google verification stays disabled."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Protocol


SYNTHETIC_AUDIENCE = "wilted-cloud-synthetic-v1"
SYNTHETIC_ISSUER = "https://issuer.synthetic.invalid"


class IdentityRejected(ValueError):
    """An identity token is invalid for this API."""


@dataclass(frozen=True, slots=True)
class IdentityClaims:
    subject: str
    project_id: str
    principal: str
    audience: str
    expires_at: int


class IdentityTokenVerifier(Protocol):
    """Trusted issuer interface; callers supply a token, never identity claims."""

    def verify(self, token: str, *, now: int) -> IdentityClaims: ...
