"""Token and device request authorization for exact API routes."""

from __future__ import annotations

import base64
import json
import re
from typing import Any

from Server.authorization import AuthorizationRejected, RequestBinding, authorize_in_transaction
from Server.ingress import IngressRejected, IngressRequest, parse_json
from Server.issuer import IdentityRejected, IdentityTokenVerifier
from Server.proof import DeviceProof, ProofRejected, SYNTHETIC_ORIGIN, canonical_range
from Server.routes import Route, resolve


_B64URL = re.compile(r"[A-Za-z0-9_-]+\Z")
_ALLOWED_HEADERS = {"authorization", "content-type", "range", "x-wilted-device-id", "x-wilted-proof"}


class AccessRejected(ValueError):
    """Request is malformed or not authenticated."""


def _headers(request: IngressRequest) -> dict[str, str]:
    result: dict[str, str] = {}
    for name, value in request.headers:
        if name != name.lower() or name not in _ALLOWED_HEADERS or name in result:
            raise AccessRejected("invalid_headers")
        if "\r" in value or "\n" in value:
            raise AccessRejected("invalid_headers")
        result[name] = value
    return result


def _decode_proof(value: str) -> DeviceProof:
    if not value or len(value) > 8192 or not _B64URL.fullmatch(value):
        raise AccessRejected("invalid_proof")
    try:
        encoded = base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))
        if base64.urlsafe_b64encode(encoded).decode("ascii").rstrip("=") != value:
            raise AccessRejected("invalid_proof")
        proof_value = json.loads(encoded.decode("utf-8"), object_pairs_hook=_unique_pairs,
                                 parse_constant=lambda _value: (_ for _ in ()).throw(AccessRejected("invalid_proof")))
        proof = DeviceProof.from_wire(proof_value)
    except (ValueError, UnicodeDecodeError, json.JSONDecodeError, ProofRejected, TypeError) as error:
        raise AccessRejected("invalid_proof") from error
    return proof


def _unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    value: dict[str, Any] = {}
    for key, child in pairs:
        if key in value:
            raise AccessRejected("invalid_proof")
        value[key] = child
    return value


def authenticate_request(request: IngressRequest, *, verifier: IdentityTokenVerifier,
                         route: Route, expected_project_id: str, now: int,
                         proof: DeviceProof | None = None) -> tuple[dict[str, Any], DeviceProof, Any, RequestBinding]:
    """Validate public envelope and signed identity before opening authority state."""
    if request.origin != SYNTHETIC_ORIGIN:
        raise AccessRejected("invalid_origin")
    resolved = resolve(request.method, request.path)
    if resolved != route:
        raise AccessRejected("invalid_route")
    headers = _headers(request)
    if set(headers) - _ALLOWED_HEADERS or "authorization" not in headers or "x-wilted-device-id" not in headers or "x-wilted-proof" not in headers:
        raise AccessRejected("invalid_headers")
    if headers.get("content-type") != "application/json":
        raise AccessRejected("invalid_headers")
    range_header = headers.get("range")
    if route.action == "media":
        try:
            byte_range = canonical_range(range_header)
        except ProofRejected as error:
            raise AccessRejected("invalid_range") from error
        if byte_range == "-":
            raise AccessRejected("invalid_range")
    else:
        if range_header is not None:
            raise AccessRejected("invalid_headers")
        byte_range = "-"
    authorization = headers["authorization"]
    if not authorization.startswith("Bearer ") or authorization.count(" ") != 1:
        raise AccessRejected("invalid_identity")
    token = authorization[7:]
    if not token or len(token) > 8192:
        raise AccessRejected("invalid_identity")
    try:
        claims = verifier.verify(token, now=now)
    except IdentityRejected as error:
        raise AccessRejected("invalid_identity") from error
    request_body = parse_json(request.body)
    if not isinstance(request_body, dict) or not isinstance(request_body.get("scope"), dict):
        raise AccessRejected("invalid_scope")
    if proof is None:
        proof = _decode_proof(headers["x-wilted-proof"])
    if proof.device_id != headers["x-wilted-device-id"]:
        raise AccessRejected("invalid_proof")
    if claims.principal not in route.allowed_principals:
        raise AccessRejected("identity_principal")
    binding = RequestBinding(request.method, request.origin, request.path, request.body,
                             byte_range, claims.principal, route.role_principals, expected_project_id)
    return request_body, proof, claims, binding


def verify_in_transaction(connection: Any, *, request_body: dict[str, Any], proof: DeviceProof,
                          claims: Any, binding: RequestBinding, now: int) -> Any:
    """Verify the current device and nonce within the same write transaction."""
    try:
        return authorize_in_transaction(connection, proof=proof, claims=claims,
                                        scope=request_body["scope"], binding=binding, now=now)
    except AuthorizationRejected as error:
        raise AccessRejected("request_rejected") from error
