"""Non-listening request dispatcher for authenticated synthetic cloud APIs."""

from __future__ import annotations

import json
import re
from dataclasses import dataclass
from typing import Any

from Server.access import AccessRejected, authenticate_request, verify_in_transaction
from Server.authority_snapshot import SnapshotError, validate_scope
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.authorization import unix_time
from Server.catalog import CatalogRejected, read_catalog_page, validate_catalog_request
from Server.devices import DEVICE_ROLES, DeviceRejected, decode_public_key, enroll, revoke
from Server.ingress import IngressRejected, IngressRequest
from Server.intent_store import (
    IntentRejected,
    apply_intent,
    read_receipts,
    validate_intent_request,
    validate_receipt_request,
)
from Server.issuer import IdentityTokenVerifier
from Server.media import LocalObjectRangeReader
from Server.media_api import MediaAPIReply, MediaReadPlan, plan_range, serve_range
from Server.proof import DeviceProof, SYNTHETIC_ORIGIN
from Server.routes import Route, resolve


_DEVICE_ID = re.compile(r"[A-Za-z0-9._:-]{1,128}\Z")
_DEVICE_SCOPE_REJECTED = object()


@dataclass(frozen=True, slots=True)
class APIResponse:
    """A bounded in-memory response with no transport side effects."""

    status: int
    body: bytes
    headers: tuple[tuple[str, str], ...] = ()


def _json(value: dict[str, Any]) -> bytes:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"),
                      allow_nan=False).encode("utf-8")


def _error(status: int, code: str) -> APIResponse:
    return APIResponse(status, _json({"accepted": False, "errorCode": code, "protocolVersion": 1}),
                       (("content-type", "application/json"),))


class APIService:
    """Dispatch only fixed routes with signed identity and a live device key."""

    def __init__(self, store: SQLiteAuthorityStore, verifier: IdentityTokenVerifier,
                 *, project_id: str, clock=unix_time,
                 object_reader: LocalObjectRangeReader | None = None,
                 allow_fixture_provider: bool = False) -> None:
        self._store = store
        self._verifier = verifier
        self._project_id = project_id
        self._clock = clock
        self._object_reader = object_reader
        self._allow_fixture_provider = allow_fixture_provider

    def handle(self, request: IngressRequest) -> APIResponse:
        """Authorize one request, reading media only after its plan commits."""
        try:
            route = resolve(request.method, request.path)
            if request.origin != SYNTHETIC_ORIGIN:
                raise AccessRejected("invalid_origin")
            body, proof, claims, binding = authenticate_request(
                request, verifier=self._verifier, route=route,
                expected_project_id=self._project_id, now=self._clock(),
            )
            scope = validate_scope(body["scope"])
            self._check_operation(route, body)
        except (AccessRejected, IngressRejected, SnapshotError, ValueError, TypeError):
            return _error(401, "unauthorized")

        def authorize(connection, _scope) -> None:
            verify_in_transaction(connection, request_body=body, proof=proof, claims=claims,
                                  binding=binding, now=self._clock())

        if route.action == "authority":
            try:
                reply = self._store.handle_authorized(body, authorize)
            except AccessRejected:
                return _error(401, "unauthorized")
            except (AuthorityRejected, SnapshotError, ValueError, TypeError, KeyError):
                return _error(409, "request_denied")
            return APIResponse(200, _json(reply))

        try:
            def update(connection):
                authorize(connection, scope)
                connection.execute("SAVEPOINT api_business")
                try:
                    if route.action == "device":
                        result = self._handle_device(connection, route, body, scope)
                    elif route.action == "catalog":
                        result = read_catalog_page(
                            connection, self._store, scope, body,
                            allow_fixture_provider=self._allow_fixture_provider,
                        )
                    elif route.action == "media":
                        headers = {name: value for name, value in request.headers}
                        result = plan_range(
                            connection, self._store, scope, body, headers.get("range"),
                            allow_fixture_provider=self._allow_fixture_provider,
                        )
                    elif route.action == "intent":
                        result = apply_intent(
                            connection, self._store, scope, body, now_ms=self._clock() * 1000,
                            allow_fixture_provider=self._allow_fixture_provider,
                        )
                    elif route.action == "receipts":
                        result = read_receipts(connection, self._store, scope, body)
                    else:
                        raise ValueError("unknown_route_action")
                except DeviceRejected:
                    connection.execute("ROLLBACK TO SAVEPOINT api_business")
                    connection.execute("RELEASE SAVEPOINT api_business")
                    if route.action == "device":
                        return APIResponse(200, _json({
                            "accepted": False, "errorCode": "device_rejected", "protocolVersion": 1,
                        }), (("content-type", "application/json"),))
                    return _error(409, "device_rejected")
                except CatalogRejected as error:
                    connection.execute("ROLLBACK TO SAVEPOINT api_business")
                    connection.execute("RELEASE SAVEPOINT api_business")
                    status = 409 if str(error) == "stale_snapshot" else 400
                    return _error(status, str(error))
                except IntentRejected as error:
                    connection.execute("ROLLBACK TO SAVEPOINT api_business")
                    connection.execute("RELEASE SAVEPOINT api_business")
                    status = 409 if str(error) == "operation_conflict" else 400
                    return _error(status, str(error))
                except AuthorityRejected:
                    connection.execute("ROLLBACK TO SAVEPOINT api_business")
                    connection.execute("RELEASE SAVEPOINT api_business")
                    if route.action == "device":
                        return _DEVICE_SCOPE_REJECTED
                    return _error(409, "request_denied")
                else:
                    connection.execute("RELEASE SAVEPOINT api_business")
                    return result

            result = self._store.authorized_transaction(update)
        except (AccessRejected, AuthorityRejected, SnapshotError, ValueError, TypeError):
            return _error(401, "unauthorized")
        if result is _DEVICE_SCOPE_REJECTED:
            return _error(401, "unauthorized")
        if isinstance(result, MediaReadPlan):
            result = serve_range(result, self._object_reader)
        if isinstance(result, MediaAPIReply):
            return APIResponse(result.status, result.body, result.headers)
        if isinstance(result, APIResponse):
            return result
        return APIResponse(200, _json(result), (("content-type", "application/json"),))

    def _handle_device(self, connection, route: Route, body: dict[str, Any], scope: dict[str, Any]) -> dict[str, Any] | APIResponse:
        if route.operation == "enroll":
            self._store.require_current_device_scope(connection, scope)
            enroll(connection, owner_id=scope["ownerID"], project_id=scope["projectID"],
                   body={key: body[key] for key in ("deviceID", "publicKey", "role")}, now=self._clock())
        else:
            self._store.require_current_device_scope(connection, scope, revocation_device_id=body["deviceID"])
            revoke(connection, owner_id=scope["ownerID"], project_id=scope["projectID"],
                   body={"deviceID": body["deviceID"]}, now=self._clock())
        return {"accepted": True, "protocolVersion": 1}

    @staticmethod
    def _check_operation(route: Route, body: dict[str, Any]) -> None:
        if route.action == "authority":
            if body.get("operation") != route.operation:
                raise AccessRejected("operation_mismatch")
            allowed = {
                "status": {"protocolVersion", "operation", "scope"},
                "beginOptIn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID", "snapshot"},
                "activateOptIn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID", "snapshotDigest", "snapshotCount"},
                "beginReturn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID"},
                "finishReturn": {"protocolVersion", "operation", "scope", "journalID", "journalGeneration", "transferID", "snapshot"},
            }[route.operation]
            if set(body) != allowed:
                raise AccessRejected("invalid_request")
        elif route.action == "device":
            allowed = {"scope", "deviceID", "publicKey", "role"} if route.operation == "enroll" else {"scope", "deviceID"}
            if set(body) != allowed:
                raise AccessRejected("invalid_request")
            if not isinstance(body.get("deviceID"), str) or _DEVICE_ID.fullmatch(body["deviceID"]) is None:
                raise AccessRejected("invalid_request")
            if route.operation == "enroll":
                role = body.get("role")
                if not isinstance(role, str) or role not in DEVICE_ROLES:
                    raise AccessRejected("invalid_request")
                try:
                    decode_public_key(body.get("publicKey"))
                except DeviceRejected as error:
                    raise AccessRejected("invalid_request") from error
        elif route.action == "catalog":
            validate_catalog_request(body)
        elif route.action == "media":
            if not isinstance(body, dict) or set(body) != {
                "scope", "episodeID", "revisionID", "manifestSHA256", "sha256", "byteCount", "generation", "etag",
            }:
                raise AccessRejected("invalid_request")
        elif route.action == "intent":
            validate_intent_request(body)
        elif route.action == "receipts":
            validate_receipt_request(body)
