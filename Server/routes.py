"""Closed API route table for the synthetic preparation authority boundary."""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True, slots=True)
class Route:
    method: str
    path: str
    action: str
    operation: str
    role_principals: frozenset[tuple[str, str]]

    @property
    def allowed_roles(self) -> frozenset[str]:
        return frozenset(role for role, _principal in self.role_principals)

    @property
    def allowed_principals(self) -> frozenset[str]:
        return frozenset(principal for _role, principal in self.role_principals)


MAC_OWNER = "mac-owner"
LISTENER = "ios-listener"
MAC_PRINCIPAL = "wilted-mac-app"
IOS_PRINCIPAL = "wilted-ios-app"
MAC_PAIR = frozenset({(MAC_OWNER, MAC_PRINCIPAL)})
STATUS_PAIRS = MAC_PAIR | frozenset({(LISTENER, IOS_PRINCIPAL)})


ROUTES: dict[tuple[str, str], Route] = {}


def _add(path: str, operation: str, role_principals: frozenset[tuple[str, str]], *, action: str = "authority") -> None:
    ROUTES[("POST", path)] = Route("POST", path, action, operation, role_principals)


_add("/v1/preparation/status", "status", STATUS_PAIRS)
for _operation in ("beginOptIn", "activateOptIn", "beginReturn", "finishReturn"):
    _path = {
        "beginOptIn": "begin-opt-in", "activateOptIn": "activate-opt-in",
        "beginReturn": "begin-return", "finishReturn": "finish-return",
    }[_operation]
    _add(f"/v1/preparation/{_path}", _operation, MAC_PAIR)
_add("/v1/devices/enroll", "enroll", MAC_PAIR, action="device")
_add("/v1/devices/revoke", "revoke", MAC_PAIR, action="device")
_add("/v1/catalog", "catalog", STATUS_PAIRS, action="catalog")
_add("/v1/media", "media", STATUS_PAIRS, action="media")
_add("/v1/intents", "intent", STATUS_PAIRS, action="intent")
_add("/v1/receipts", "receipts", STATUS_PAIRS, action="receipts")


def resolve(method: str, path: str) -> Route:
    """Resolve one exact route; query, encoded, and ambiguous paths are denied."""
    if (not isinstance(method, str) or not isinstance(path, str) or len(path) > 256
            or "?" in path or "#" in path or "%" in path or "\\" in path
            or "//" in path or any(part in {".", ".."} for part in path.split("/"))):
        raise ValueError("invalid_route")
    route = ROUTES.get((method, path))
    if route is None:
        raise ValueError("route_not_found")
    return route
