"""Bounded download of one public MP3 enclosure to a local file."""

from __future__ import annotations

import hashlib
import ipaddress
import os
import socket
import time
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Callable, Protocol
from urllib.parse import urljoin

from Server.fetch import PinnedHTTPSClient, content_length, response_headers
from Server.public_fetch import (
    FetchRejected, PublicURL, Resolver, parse_enclosure_url, resolve_public_addresses,
)


MAX_BYTES = 250 * 1024 * 1024
MAX_REDIRECTS = 10
MAX_DEADLINE_SECONDS = 600.0
CHUNK_BYTES = 64 * 1024
# Hosts label MP3 files loosely. The file's first bytes decide whether it is one.
_MP3_MEDIA_TYPES = {"", "audio/mpeg", "audio/mp3", "audio/mpeg3", "audio/x-mp3", "audio/x-mpeg",
                    "application/octet-stream", "binary/octet-stream"}
_USED_HEADERS = frozenset({"location", "content-encoding", "content-length", "content-type",
                           "transfer-encoding"})


class FetchResponse(Protocol):
    status: int
    headers: tuple[tuple[str, str], ...]
    connected_ip: str
    tls_verified: bool

    def read(self, size: int) -> bytes: ...
    def close(self) -> None: ...


class FetchTransport(Protocol):
    """Injected TLS transport; it connects only to the supplied pinned address."""

    def open(self, *, url: PublicURL, pinned_ip: str, tls_server_name: str,
             deadline: float) -> FetchResponse: ...


@dataclass(frozen=True, slots=True)
class FetchedEnclosure:
    """Verified local enclosure metadata; it deliberately carries no address."""

    sha256: str
    byte_count: int
    media_type: str


class SystemResolver:
    """Resolve a hostname through the platform resolver under a deadline."""

    def resolve(self, hostname: str, *, timeout: float) -> list[str]:
        if timeout <= 0:
            raise TimeoutError("dns deadline")
        return [str(info[4][0]) for info in socket.getaddrinfo(hostname, 443, type=socket.SOCK_STREAM)]


class EnclosureFetcher:
    """Stream one public HTTPS MP3 to a caller-owned new local file."""

    def __init__(self, *, resolver: Resolver | None = None,
                 transport: FetchTransport | None = None,
                 clock: Callable[[], float] = time.monotonic,
                 deadline_seconds: float = MAX_DEADLINE_SECONDS,
                 max_redirects: int = MAX_REDIRECTS,
                 max_bytes: int = MAX_BYTES) -> None:
        if (not 0 < deadline_seconds <= MAX_DEADLINE_SECONDS
                or not 0 <= max_redirects <= MAX_REDIRECTS
                or not 1 <= max_bytes <= MAX_BYTES):
            raise ValueError("invalid fetch limits")
        self._resolver = resolver or SystemResolver()
        self._transport = transport or PinnedHTTPSClient(
            max_deadline_seconds=deadline_seconds)
        self._clock = clock
        self._deadline_seconds = deadline_seconds
        self._max_redirects = max_redirects
        self._max_bytes = max_bytes

    def fetch(self, address: str, destination: Path) -> FetchedEnclosure:
        """Download ``address`` to a new file and return its hash and byte count."""
        deadline = self._clock() + self._deadline_seconds
        current = parse_enclosure_url(address)
        sink: BinaryIO | None = None
        created = False
        try:
            for redirect_number in range(self._max_redirects + 1):
                remaining = deadline - self._clock()
                if remaining <= 0:
                    raise FetchRejected("deadline_exceeded")
                addresses = resolve_public_addresses(
                    self._resolver, current.hostname, timeout=remaining)
                if deadline - self._clock() <= 0:
                    raise FetchRejected("deadline_exceeded")
                try:
                    response = self._transport.open(
                        url=current, pinned_ip=addresses[0],
                        tls_server_name=current.hostname, deadline=deadline)
                except FetchRejected:
                    raise
                except Exception:
                    raise FetchRejected("transport_failed") from None
                try:
                    if deadline - self._clock() <= 0:
                        raise FetchRejected("deadline_exceeded")
                    try:
                        connected = ipaddress.ip_address(response.connected_ip).compressed
                    except ValueError:
                        raise FetchRejected("connection_pin_mismatch") from None
                    if connected != addresses[0] or response.tls_verified is not True:
                        raise FetchRejected("connection_pin_mismatch")
                    headers = response_headers(response.headers, only=_USED_HEADERS)
                    if response.status in {301, 302, 303, 307, 308}:
                        location = headers.get("location")
                        if location is None or redirect_number >= self._max_redirects:
                            raise FetchRejected("redirect_rejected")
                        try:
                            next_address = urljoin(current.url, location)
                        except ValueError:
                            raise FetchRejected("invalid_url") from None
                        current = parse_enclosure_url(next_address)
                        continue
                    if response.status != 200:
                        raise FetchRejected("http_status_rejected")
                    if headers.get("content-encoding", "identity").lower() not in {"identity", ""}:
                        raise FetchRejected("content_encoding_rejected")
                    expected = content_length(headers, self._max_bytes)
                    media_type = headers.get("content-type", "").split(";", 1)[0].strip().lower()
                    if media_type not in _MP3_MEDIA_TYPES:
                        raise FetchRejected("unsupported_media_type")
                    digest = hashlib.sha256()
                    total = 0
                    prefix = bytearray()
                    validated = False
                    try:
                        sink = destination.open("xb")
                        created = True
                    except OSError:
                        raise FetchRejected("staging_write_failed") from None
                    try:
                        while True:
                            if deadline - self._clock() <= 0:
                                raise FetchRejected("deadline_exceeded")
                            try:
                                chunk = response.read(
                                    min(CHUNK_BYTES, self._max_bytes - total + 1))
                            except TimeoutError:
                                raise FetchRejected("deadline_exceeded") from None
                            except Exception:
                                raise FetchRejected("transport_failed") from None
                            if deadline - self._clock() <= 0:
                                raise FetchRejected("deadline_exceeded")
                            if not isinstance(chunk, bytes):
                                raise FetchRejected("invalid_response")
                            if not chunk:
                                break
                            total += len(chunk)
                            if total > self._max_bytes or (expected is not None and total > expected):
                                raise FetchRejected("response_too_large")
                            if len(prefix) < 32:
                                prefix.extend(chunk[:32 - len(prefix)])
                                if len(prefix) >= 3 and not validated:
                                    if not _is_mp3_prefix(prefix):
                                        raise FetchRejected("unsupported_media_type")
                                    validated = True
                            digest.update(chunk)
                            try:
                                written = sink.write(chunk)
                            except Exception:
                                raise FetchRejected("staging_write_failed") from None
                            if written != len(chunk):
                                raise FetchRejected("staging_write_failed")
                        if not validated:
                            raise FetchRejected("unsupported_media_type")
                        if expected is not None and total != expected:
                            raise FetchRejected("truncated_response")
                        if total <= 0:
                            raise FetchRejected("empty_response")
                        try:
                            sink.flush()
                            os.fsync(sink.fileno())
                            sink.close()
                        except Exception:
                            raise FetchRejected("staging_write_failed") from None
                        sink = None
                        return FetchedEnclosure(digest.hexdigest(), total, media_type)
                    except FetchRejected:
                        raise
                finally:
                    try:
                        response.close()
                    except Exception:
                        pass
            raise FetchRejected("redirect_rejected")
        except FetchRejected:
            self._discard(sink, destination, created)
            raise
        except Exception:
            self._discard(sink, destination, created)
            raise FetchRejected("transport_failed") from None

    @staticmethod
    def _discard(sink: BinaryIO | None, destination: Path, created: bool) -> None:
        if sink is not None:
            try:
                sink.close()
            except Exception:
                pass
        if created:
            try:
                destination.unlink(missing_ok=True)
            except OSError:
                pass


def _is_mp3_prefix(prefix: bytes) -> bool:
    if prefix.startswith(b"ID3"):
        return True
    if len(prefix) >= 2 and prefix[0] == 0xFF and (prefix[1] & 0xE0) == 0xE0:
        version = (prefix[1] >> 3) & 0x03
        layer = (prefix[1] >> 1) & 0x03
        return version != 1 and layer != 0
    return False
