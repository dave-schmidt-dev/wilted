"""Strict parsing for the injected, non-listening API request boundary."""

from __future__ import annotations

import base64
import json
import re
from dataclasses import dataclass
from typing import Any


MAX_BODY_BYTES = 2_000_000
MAX_JSON_DEPTH = 32
_B64URL = re.compile(r"[A-Za-z0-9_-]*\Z")


class IngressRejected(ValueError):
    """Malformed request data rejected before any protected store read."""


def _unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise IngressRejected("duplicate_json_key")
        result[key] = value
    return result


def _no_constant(_value: str) -> None:
    raise IngressRejected("nonfinite_number")


def _depth(value: Any, level: int = 0) -> None:
    if level > MAX_JSON_DEPTH:
        raise IngressRejected("json_too_deep")
    if isinstance(value, dict):
        for key, child in value.items():
            if not isinstance(key, str):
                raise IngressRejected("invalid_json")
            _depth(child, level + 1)
    elif isinstance(value, list):
        for child in value:
            _depth(child, level + 1)


def parse_json(body: bytes) -> Any:
    """Decode bounded UTF-8 JSON, refusing duplicate keys and nonfinite values."""
    if not isinstance(body, bytes) or not body or len(body) > MAX_BODY_BYTES or body.startswith(b"\xef\xbb\xbf"):
        raise IngressRejected("invalid_body")
    try:
        value = json.loads(body.decode("utf-8", errors="strict"), object_pairs_hook=_unique_pairs,
                           parse_constant=_no_constant)
    except (UnicodeDecodeError, json.JSONDecodeError, RecursionError, ValueError) as error:
        raise IngressRejected("invalid_body") from error
    _depth(value)
    return value


@dataclass(frozen=True, slots=True)
class IngressRequest:
    method: str
    origin: str
    path: str
    headers: tuple[tuple[str, str], ...]
    body: bytes


def decode_bridge_request(value: Any) -> IngressRequest:
    """Decode one JSON stdin envelope without collapsing duplicate headers."""
    if not isinstance(value, dict) or set(value) != {"method", "origin", "path", "headers", "body"}:
        raise IngressRejected("invalid_envelope")
    if not all(isinstance(value[name], str) for name in ("method", "origin", "path", "body")):
        raise IngressRejected("invalid_envelope")
    headers = value["headers"]
    if not isinstance(headers, list) or len(headers) > 8:
        raise IngressRejected("invalid_headers")
    parsed: list[tuple[str, str]] = []
    for pair in headers:
        if (not isinstance(pair, list) or len(pair) != 2
                or not isinstance(pair[0], str) or not isinstance(pair[1], str)):
            raise IngressRejected("invalid_headers")
        parsed.append((pair[0], pair[1]))
    try:
        encoded = value["body"]
        if not _B64URL.fullmatch(encoded):
            raise IngressRejected("invalid_body")
        body = base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4))
        if base64.urlsafe_b64encode(body).decode("ascii").rstrip("=") != encoded:
            raise IngressRejected("invalid_body")
    except (ValueError, TypeError) as error:
        raise IngressRejected("invalid_body") from error
    if len(body) > MAX_BODY_BYTES:
        raise IngressRejected("invalid_body")
    return IngressRequest(value["method"], value["origin"], value["path"], tuple(parsed), body)
