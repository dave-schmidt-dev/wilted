"""Least-privilege offline scheduler and worker capability checks."""

from __future__ import annotations

import unittest

from Server.auth_fixture import SyntheticIssuer
from Server.issuer import SYNTHETIC_AUDIENCE
from Server.service_access import SERVICE_AUDIENCE, ServiceAccess, ServiceAccessRejected, ServiceIdentity
from Server.tests.test_authority import fixture
from Server.tokens import SyntheticTokenVerifier


class ServiceAccessTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scope = fixture()["activeScope"]
        self.now = 1_800_000_000
        self.issuer = SyntheticIssuer()
        self.verifier = SyntheticTokenVerifier(self.issuer.public_key, audience=SERVICE_AUDIENCE)
        self.scheduler = ServiceIdentity("scheduler-sub", "scheduler-principal", self.scope["projectID"])
        self.worker = ServiceIdentity("worker-sub", "worker-principal", self.scope["projectID"])
        self.access = ServiceAccess(verifier=self.verifier, scheduler=self.scheduler,
                                    worker=self.worker, scope=self.scope, clock=lambda: self.now)
        self.scheduler_token = self._token(self.scheduler)
        self.worker_token = self._token(self.worker)

    def _token(self, identity: ServiceIdentity, *, expires_at: int | None = None,
               audience: str = SERVICE_AUDIENCE) -> str:
        return self.issuer.issue(subject=identity.subject, principal=identity.principal,
                                 project_id=identity.project_id, expires_at=expires_at or self.now + 30,
                                 audience=audience)

    def test_signed_synthetic_principals_receive_separate_exact_scope_capabilities(self) -> None:
        poll = self.access.authorize_poll(self.scheduler_token, feed_id=self.scope["feedID"])
        worker = self.access.authorize_worker(self.worker_token)
        self.access.require_scheduler(poll, scope=self.scope)
        self.access.require_worker(worker, scope=self.scope)
        with self.assertRaises(ServiceAccessRejected):
            self.access.require_worker(poll, scope=self.scope)
        with self.assertRaises(ServiceAccessRejected):
            self.access.require_scheduler(worker, scope=self.scope)
        with self.assertRaises(ServiceAccessRejected):
            self.access.authorize_poll(self.scheduler_token, feed_id="another-feed")
        wrong_scope = dict(self.scope, epoch=self.scope["epoch"] + 1)
        with self.assertRaises(ServiceAccessRejected):
            self.access.require_worker(worker, scope=wrong_scope)

    def test_expiry_is_checked_when_authorizing_and_on_every_protected_entry(self) -> None:
        token = self._token(self.worker, expires_at=self.now + 2)
        capability = self.access.authorize_worker(token)
        self.access.require_worker(capability, scope=self.scope)
        self.now += 2
        with self.assertRaises(ServiceAccessRejected):
            self.access.require_worker(capability, scope=self.scope)
        with self.assertRaises(ServiceAccessRejected):
            self.access.authorize_worker(token)

    def test_wrong_claims_audience_and_identical_principals_are_denied(self) -> None:
        wrong_identity = self._token(ServiceIdentity("other", self.worker.principal, self.worker.project_id))
        with self.assertRaises(ServiceAccessRejected):
            self.access.authorize_worker(wrong_identity)
        wrong_audience = self._token(self.worker, audience=SYNTHETIC_AUDIENCE)
        with self.assertRaises(ServiceAccessRejected):
            self.access.authorize_worker(wrong_audience)
        expired = self._token(self.worker, expires_at=self.now)
        with self.assertRaises(ServiceAccessRejected):
            self.access.authorize_worker(expired)
        with self.assertRaises(ValueError):
            ServiceAccess(verifier=self.verifier, scheduler=self.scheduler, worker=self.scheduler,
                          scope=self.scope, clock=lambda: self.now)
        shared_subject = ServiceIdentity(self.scheduler.subject, "different-principal", self.scheduler.project_id)
        with self.assertRaises(ValueError):
            ServiceAccess(verifier=self.verifier, scheduler=self.scheduler, worker=shared_subject,
                          scope=self.scope, clock=lambda: self.now)

    def test_capabilities_are_bound_to_the_authorizer_instance_and_identity(self) -> None:
        capability = self.access.authorize_worker(self.worker_token)
        unrelated_issuer = SyntheticIssuer()
        other_key_access = ServiceAccess(
            verifier=SyntheticTokenVerifier(unrelated_issuer.public_key, audience=SERVICE_AUDIENCE),
            scheduler=self.scheduler, worker=self.worker, scope=self.scope, clock=lambda: self.now,
        )
        with self.assertRaises(ServiceAccessRejected):
            other_key_access.require_worker(capability, scope=self.scope)

        other_identity_access = ServiceAccess(
            verifier=self.verifier, scheduler=self.scheduler,
            worker=ServiceIdentity("other-worker", "other-principal", self.scope["projectID"]),
            scope=self.scope, clock=lambda: self.now,
        )
        with self.assertRaises(ServiceAccessRejected):
            other_identity_access.require_worker(capability, scope=self.scope)


if __name__ == "__main__":
    unittest.main(verbosity=2)
