"""Public HTTPS destination validation for feed and immutable asset fetches."""

from __future__ import annotations

import ipaddress
import re
import threading
from dataclasses import dataclass
from typing import Protocol
from urllib.parse import unquote, urlsplit


class FetchRejected(ValueError):
    """A destination is outside the configured public-origin boundary."""


@dataclass(frozen=True, slots=True)
class PublicURL:
    url: str
    origin: str
    hostname: str
    path: str
    query: str = ""

    @property
    def target(self) -> str:
        """Return the complete request target, including any query string."""
        return f"{self.path}?{self.query}" if self.query else self.path


class Resolver(Protocol):
    """Injectable DNS lookup used before a pinned connection is opened."""

    def resolve(self, hostname: str, *, timeout: float) -> list[str]: ...


_IPV4_CARRYING_TRANSITIONS = tuple(ipaddress.ip_network(value) for value in (
    "64:ff9b::/96",       # Well-known NAT64 prefix.
    "64:ff9b:1::/48",     # Local-use NAT64 prefix.
    "2002::/16",          # 6to4.
    "2001::/32",          # Teredo.
))


def _safe_path(path: str) -> str:
    if not isinstance(path, str) or len(path) > 2048 or not path.startswith("/"):
        raise FetchRejected("unsafe_path")
    lowered = path.lower()
    if any(marker in lowered for marker in ("%2f", "%5c", "%2e", "%00", "%25", "%3f", "%23")) or "\\" in path:
        raise FetchRejected("unsafe_path")
    try:
        decoded = unquote(path, errors="strict")
    except (UnicodeDecodeError, ValueError):
        raise FetchRejected("unsafe_path") from None
    if "%" in decoded or any(ord(character) < 0x20 or ord(character) >= 0x7f for character in decoded):
        raise FetchRejected("unsafe_path")
    segments = decoded.split("/")
    if any(part in {".", ".."} for part in segments):
        raise FetchRejected("unsafe_path")
    for segment in segments:
        lowered_segment = segment.lower()
        if any(secret in lowered_segment for secret in (
            "token=", "access_token", "api_key", "api-key", "apikey", "auth=",
            "secret", "password", "credential", "private",
        )) or lowered_segment in {"token", "auth", "private"}:
            raise FetchRejected("credential_path")
    return path


def parse_public_url(value: str, *, allowed_origins: frozenset[str]) -> PublicURL:
    """Require an exact configured HTTPS origin and an unambiguous public path."""
    if (not isinstance(value, str) or not value or len(value) > 4096
            or any(ord(character) <= 0x20 or ord(character) >= 0x7f for character in value)
            or "\\" in value):
        raise FetchRejected("invalid_url")
    try:
        parsed = urlsplit(value)
        port = parsed.port
    except ValueError:
        raise FetchRejected("invalid_url") from None
    hostname = parsed.hostname
    if (parsed.scheme != "https" or not hostname or parsed.netloc != hostname
            or parsed.username is not None or parsed.password is not None
            or port is not None or parsed.query or parsed.fragment or "?" in value or "#" in value
            or hostname != hostname.lower() or hostname.endswith(".") or "%" in hostname):
        raise FetchRejected("invalid_url")
    if not hostname.isascii() or len(hostname) > 253 or ".." in hostname:
        raise FetchRejected("invalid_host")
    labels = hostname.split(".")
    if len(labels) < 2 or "xn--" in hostname:
        raise FetchRejected("invalid_host")
    if any(len(label) > 63 or re.fullmatch(r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?", label) is None for label in labels):
        raise FetchRejected("invalid_host")
    if not re.fullmatch(r"[a-z]{2,63}", labels[-1]):
        raise FetchRejected("invalid_host")
    if all(re.fullmatch(r"(?:[0-9]+|0x[0-9a-f]+)", label) for label in labels):
        raise FetchRejected("ip_literal")
    if (hostname in {"localhost", "local", "test", "invalid", "internal", "home.arpa"}
            or hostname.endswith((".localhost", ".local", ".test", ".invalid", ".internal", ".home.arpa"))):
        raise FetchRejected("private_host")
    try:
        ipaddress.ip_address(hostname)
    except ValueError:
        pass
    else:
        raise FetchRejected("ip_literal")
    origin = "https://" + hostname
    if origin not in allowed_origins:
        raise FetchRejected("origin_not_allowlisted")
    path = _safe_path(parsed.path or "/")
    return PublicURL(origin + path, origin, hostname, path)


def parse_enclosure_url(value: str) -> PublicURL:
    """Require one HTTPS enclosure URL, preserving its signed query string.

    Hosts redirect to forms such as ``https://CDN.example:443/a.mp3?#t``, so the
    default port, letter case and a fragment are normalized, not refused.
    """
    if (not isinstance(value, str) or not value or len(value) > 4096
            or any(ord(character) <= 0x20 or ord(character) >= 0x7f for character in value)
            or "\\" in value):
        raise FetchRejected("invalid_url")
    try:
        parsed = urlsplit(value)
        port = parsed.port
    except ValueError:
        raise FetchRejected("invalid_url") from None
    hostname = parsed.hostname
    if (parsed.scheme != "https" or not hostname
            or parsed.username is not None or parsed.password is not None
            or port not in {None, 443} or hostname.endswith(".") or "%" in hostname):
        raise FetchRejected("invalid_url")
    if not hostname.isascii() or len(hostname) > 253 or ".." in hostname:
        raise FetchRejected("invalid_host")
    labels = hostname.split(".")
    if len(labels) < 2 or "xn--" in hostname:
        raise FetchRejected("invalid_host")
    if any(len(label) > 63 or re.fullmatch(r"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?", label) is None for label in labels):
        raise FetchRejected("invalid_host")
    if not re.fullmatch(r"[a-z]{2,63}", labels[-1]):
        raise FetchRejected("invalid_host")
    if all(re.fullmatch(r"(?:[0-9]+|0x[0-9a-f]+)", label) for label in labels):
        raise FetchRejected("ip_literal")
    if (hostname in {"localhost", "local", "test", "invalid", "internal", "home.arpa"}
            or hostname.endswith((".localhost", ".local", ".test", ".invalid", ".internal", ".home.arpa"))):
        raise FetchRejected("private_host")
    try:
        ipaddress.ip_address(hostname)
    except ValueError:
        pass
    else:
        raise FetchRejected("ip_literal")
    # Podcast trackers put an encoded address or a signature inside the path, so
    # the path is sent exactly as published. Only the host decides where we connect.
    path = parsed.path or "/"
    query = parsed.query
    origin = "https://" + hostname
    target = path + (f"?{query}" if query else "")
    return PublicURL(origin + target, origin, hostname, path, query)


def resolve_public_addresses(resolver: Resolver, hostname: str, *, timeout: float) -> tuple[str, ...]:
    """Reject empty, mixed, private, reserved, or oversized DNS answer sets.

    Every lookup is bounded with a daemon thread so an unresponsive resolver
    cannot hold a fetch past its remaining deadline.
    """
    if timeout <= 0:
        raise FetchRejected("deadline_exceeded")
    outcome: dict[str, object] = {}
    finished = threading.Event()

    def lookup() -> None:
        try:
            outcome["answers"] = resolver.resolve(hostname, timeout=timeout)
        except Exception:
            outcome["failed"] = True
        finally:
            finished.set()

    thread = threading.Thread(target=lookup, name="wilted-dns-lookup", daemon=True)
    thread.start()
    if not finished.wait(timeout):
        raise FetchRejected("dns_timeout")
    if "failed" in outcome:
        raise FetchRejected("dns_failed")
    answers = outcome.get("answers")
    if not isinstance(answers, list) or not answers or len(answers) > 32:
        raise FetchRejected("dns_failed")
    addresses: set[str] = set()
    for value in answers:
        if not isinstance(value, str) or "%" in value:
            raise FetchRejected("dns_failed")
        try:
            address = ipaddress.ip_address(value)
        except (ValueError, TypeError):
            raise FetchRejected("dns_failed") from None
        if isinstance(address, ipaddress.IPv6Address) and (
                address.ipv4_mapped is not None
                or any(address in network for network in _IPV4_CARRYING_TRANSITIONS)):
            raise FetchRejected("private_address")
        if (not address.is_global or address.is_multicast or address.is_unspecified
                or address.is_reserved or getattr(address, "is_site_local", False)):
            raise FetchRejected("private_address")
        addresses.add(address.compressed)
    if not addresses:
        raise FetchRejected("dns_failed")
    # Prefer IPv4 so a dual-stack host takes its IPv4 connection first.
    ordered = sorted(addresses, key=lambda value: (ipaddress.ip_address(value).version, value))
    return tuple(ordered)
