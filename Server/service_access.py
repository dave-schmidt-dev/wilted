"""Separate offline scheduler and worker capabilities for synthetic feeds."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Callable

from Server.issuer import SYNTHETIC_ISSUER
from Server.issuer import IdentityRejected, IdentityTokenVerifier
from Server.tokens import SyntheticTokenVerifier


SERVICE_AUDIENCE = "wilted-cloud-service-synthetic-v1"


class ServiceAccessRejected(ValueError):
    """A token does not authorize the configured offline service capability."""


@dataclass(frozen=True, slots=True)
class SchedulerCapability:
    """Typed proof that only the configured hourly poll service was verified."""

    feed_id: str
    project_id: str
    scope_key: tuple[tuple[str, object], ...]
    expires_at: int
    _clock: Callable[[], int]
    _seal: object


@dataclass(frozen=True, slots=True)
class WorkerCapability:
    """Typed proof that only the configured single worker was verified."""

    project_id: str
    scope_key: tuple[tuple[str, object], ...]
    expires_at: int
    _clock: Callable[[], int]
    _seal: object


@dataclass(frozen=True, slots=True)
class ServiceIdentity:
    """Fixed service identity; target owner, project and feed come from config."""

    subject: str
    principal: str
    project_id: str


class ServiceAccess:
    """Verify scheduler and worker service tokens without opening a listener."""

    def __init__(self, *, verifier: IdentityTokenVerifier, scheduler: ServiceIdentity,
                 worker: ServiceIdentity, scope: dict[str, object], clock: Callable[[], int]) -> None:
        feed_id = scope.get("feedID")
        if (not isinstance(feed_id, str) or not feed_id or scheduler.project_id != worker.project_id
                or scheduler.project_id != scope.get("projectID")
                or (scheduler.subject, scheduler.principal) == (worker.subject, worker.principal)
                or scheduler.subject == worker.subject or scheduler.principal == worker.principal):
            raise ValueError("service scope configuration is invalid")
        if (not isinstance(verifier, SyntheticTokenVerifier)
                or getattr(verifier, "_audience", None) != SERVICE_AUDIENCE
                or getattr(verifier, "_issuer", None) != SYNTHETIC_ISSUER):
            raise ValueError("service verifier must use the dedicated synthetic issuer and audience")
        self._verifier = verifier
        self._scheduler = scheduler
        self._worker = worker
        self._feed_id = feed_id
        self._scope_key = tuple(sorted(scope.items()))
        self._clock = clock
        self._seal = object()

    def authorize_poll(self, token: str, *, feed_id: str | None = None) -> SchedulerCapability:
        """Authorize one poll for the single configured feed only."""
        if feed_id is not None and feed_id != self._feed_id:
            raise ServiceAccessRejected("feed_scope_denied")
        claims = self._verify(token, self._scheduler)
        return SchedulerCapability(self._feed_id, claims.project_id, self._scope_key,
                                   claims.expires_at, self._clock, self._seal)

    def authorize_worker(self, token: str) -> WorkerCapability:
        """Authorize the separate lease/render worker entry."""
        claims = self._verify(token, self._worker)
        return WorkerCapability(claims.project_id, self._scope_key,
                                claims.expires_at, self._clock, self._seal)

    def require_scheduler(self, capability: object, *, scope: dict[str, object]) -> None:
        scope_key = tuple(sorted(scope.items()))
        if (not isinstance(capability, SchedulerCapability) or capability._seal is not self._seal
                or capability.scope_key != scope_key or capability.feed_id != scope.get("feedID")
                or capability.project_id != scope.get("projectID") or capability._clock() >= capability.expires_at):
            raise ServiceAccessRejected("scheduler_capability_required")

    def require_worker(self, capability: object, *, scope: dict[str, object]) -> None:
        scope_key = tuple(sorted(scope.items()))
        if (not isinstance(capability, WorkerCapability) or capability._seal is not self._seal
                or capability.scope_key != scope_key or capability.project_id != scope.get("projectID")
                or capability._clock() >= capability.expires_at):
            raise ServiceAccessRejected("worker_capability_required")

    def _verify(self, token: str, expected: ServiceIdentity):
        try:
            claims = self._verifier.verify(token, now=self._clock())
        except IdentityRejected as error:
            raise ServiceAccessRejected("invalid_service_identity") from error
        if (claims.subject != expected.subject or claims.principal != expected.principal
                or claims.project_id != expected.project_id):
            raise ServiceAccessRejected("service_identity_mismatch")
        return claims
