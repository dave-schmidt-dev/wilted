"""Bounded public HTTPS fetches with per-hop DNS and connection pinning."""

from __future__ import annotations

import http.client
import hashlib
import io
import ipaddress
import select
import socket
import ssl
import time
from typing import BinaryIO
from dataclasses import dataclass
from typing import Protocol
from urllib.parse import urljoin

from Server.public_fetch import FetchRejected, PublicURL, Resolver, parse_public_url, resolve_public_addresses


FEED_MAX_BYTES = 16 * 1024 * 1024
ASSET_MAX_BYTES = 250 * 1024 * 1024
MAX_REDIRECTS = 3
MAX_DEADLINE_SECONDS = 45.0
CHUNK_BYTES = 64 * 1024


class FetchResponse(Protocol):
    status: int
    headers: tuple[tuple[str, str], ...]
    connected_ip: str
    tls_verified: bool

    def read(self, size: int) -> bytes: ...
    def close(self) -> None: ...


class FetchTransport(Protocol):
    """Injected transport; it must connect only to the supplied pinned address."""

    def open(self, *, url: PublicURL, pinned_ip: str, tls_server_name: str,
             deadline: float) -> FetchResponse: ...


@dataclass(frozen=True, slots=True)
class FetchPolicy:
    feed_origins: frozenset[str]
    asset_origins: frozenset[str]


@dataclass(frozen=True, slots=True)
class FetchResult:
    body: bytes | None
    byte_count: int
    content_sha256: str
    content_type: str
    etag: str | None


class _DeadlineReader(io.RawIOBase):
    """Bound every TLS read to the same monotonic request deadline."""

    def __init__(self, connection: ssl.SSLSocket, deadline: float) -> None:
        self._connection = connection
        self._deadline = deadline

    def readable(self) -> bool:
        return True

    def readinto(self, buffer) -> int:
        while True:
            remaining = self._deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("deadline exceeded")
            try:
                return self._connection.recv_into(buffer)
            except ssl.SSLWantReadError:
                _wait(self._connection, readable=True, deadline=self._deadline)
            except ssl.SSLWantWriteError:
                _wait(self._connection, readable=False, deadline=self._deadline)


class _ResponseSocket:
    def __init__(self, reader: io.RawIOBase) -> None:
        self._reader = io.BufferedReader(reader)

    def makefile(self, mode: str, *_args, **_kwargs):
        if mode != "rb":
            raise OSError("unsupported response stream")
        return self._reader


def _wait(connection: ssl.SSLSocket, *, readable: bool, deadline: float) -> None:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError("deadline exceeded")
    read_set = [connection] if readable else []
    write_set = [] if readable else [connection]
    ready = select.select(read_set, write_set, [], remaining)
    if not ready[0] and not ready[1]:
        raise TimeoutError("deadline exceeded")


class _PinnedResponse:
    def __init__(self, response: http.client.HTTPResponse, connection: ssl.SSLSocket,
                 connected_ip: str) -> None:
        self._response = response
        self._connection = connection
        self.connected_ip = connected_ip
        self.status = response.status
        self.headers = tuple(response.getheaders())
        self.tls_verified = True

    def read(self, size: int) -> bytes:
        return self._response.read(size)

    def close(self) -> None:
        try:
            self._response.close()
        finally:
            self._connection.close()


class PinnedHTTPSClient:
    """Minimal HTTPS GET transport pinned to a prevalidated public IP."""

    def __init__(self, *, max_deadline_seconds: float = MAX_DEADLINE_SECONDS) -> None:
        if not 0 < max_deadline_seconds <= 24 * 60 * 60:
            raise ValueError("invalid fetch deadline")
        self._context = ssl.create_default_context()
        self._context.check_hostname = True
        self._context.verify_mode = ssl.CERT_REQUIRED
        self._max_deadline_seconds = max_deadline_seconds

    def open(self, *, url: PublicURL, pinned_ip: str, tls_server_name: str,
             deadline: float) -> FetchResponse:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or remaining > self._max_deadline_seconds:
            raise FetchRejected("deadline_exceeded")
        raw: socket.socket | None = None
        secure: ssl.SSLSocket | None = None
        try:
            selected_ip = ipaddress.ip_address(pinned_ip)
            raw = socket.create_connection((selected_ip.compressed, 443), timeout=remaining)
            peer_ip = ipaddress.ip_address(raw.getpeername()[0])
            if peer_ip != selected_ip:
                raise FetchRejected("connection_pin_mismatch")
            secure = self._context.wrap_socket(raw, server_hostname=tls_server_name,
                                               do_handshake_on_connect=False)
            secure.setblocking(False)
            while True:
                try:
                    secure.do_handshake()
                    break
                except ssl.SSLWantReadError:
                    _wait(secure, readable=True, deadline=deadline)
                except ssl.SSLWantWriteError:
                    _wait(secure, readable=False, deadline=deadline)
            target = url.target
            request = (
                f"GET {target} HTTP/1.1\r\n"
                f"Host: {tls_server_name}\r\n"
                "User-Agent: Wilted-Cloud-Fetch/1\r\n"
                "Accept: */*\r\n"
                "Connection: close\r\n\r\n"
            ).encode("ascii")
            sent = 0
            while sent < len(request):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise FetchRejected("deadline_exceeded")
                try:
                    sent += secure.send(request[sent:])
                except ssl.SSLWantReadError:
                    _wait(secure, readable=True, deadline=deadline)
                except ssl.SSLWantWriteError:
                    _wait(secure, readable=False, deadline=deadline)
            response = http.client.HTTPResponse(_ResponseSocket(_DeadlineReader(secure, deadline)))
            response.begin()
            return _PinnedResponse(response, secure, peer_ip.compressed)
        except FetchRejected:
            if secure is not None:
                secure.close()
            elif raw is not None:
                raw.close()
            raise
        except Exception:
            if secure is not None:
                secure.close()
            elif raw is not None:
                raw.close()
            raise FetchRejected("transport_failed") from None


class PublicFetcher:
    """Fetch only feed-approved public origins with strict byte and time caps."""

    def __init__(self, *, policies: dict[str, FetchPolicy], resolver: Resolver,
                 transport: FetchTransport, clock=time.monotonic,
                 deadline_seconds: float = MAX_DEADLINE_SECONDS,
                 max_redirects: int = MAX_REDIRECTS,
                 feed_max_bytes: int = FEED_MAX_BYTES, asset_max_bytes: int = ASSET_MAX_BYTES) -> None:
        if (not 0 < deadline_seconds <= MAX_DEADLINE_SECONDS or not 0 <= max_redirects <= MAX_REDIRECTS
                or not 1 <= feed_max_bytes <= FEED_MAX_BYTES
                or not 1 <= asset_max_bytes <= ASSET_MAX_BYTES):
            raise ValueError("invalid fetch limits")
        self._policies = dict(policies)
        self._resolver = resolver
        self._transport = transport
        self._clock = clock
        self._deadline_seconds = deadline_seconds
        self._max_redirects = max_redirects
        self._limits = {"feed": feed_max_bytes, "asset": asset_max_bytes}

    def fetch(self, *, feed_id: str, resource: str, url: str,
              sink: BinaryIO | None = None, expected_etag: str | None = None,
              expected_sha256: str | None = None, expected_bytes: int | None = None) -> FetchResult:
        """Fetch a feed or stream an asset to a caller-owned staging sink.

        Asset callers must provide a temporary sink and publish it only after
        this method returns a matching byte count and digest.
        """
        policy = self._policies.get(feed_id)
        if policy is None or resource not in {"feed", "asset"}:
            raise FetchRejected("feed_not_allowlisted")
        if resource == "asset" and sink is None:
            raise FetchRejected("asset_sink_required")
        if expected_bytes is not None and (type(expected_bytes) is not int or expected_bytes < 0
                                           or expected_bytes > self._limits[resource]):
            raise FetchRejected("invalid_expectation")
        if expected_sha256 is not None and (not isinstance(expected_sha256, str)
                                            or len(expected_sha256) != 64
                                            or any(ch not in "0123456789abcdef" for ch in expected_sha256)):
            raise FetchRejected("invalid_expectation")
        origins = policy.feed_origins if resource == "feed" else policy.asset_origins
        if not origins:
            raise FetchRejected("origin_not_allowlisted")
        max_bytes = self._limits[resource]
        deadline = self._clock() + self._deadline_seconds
        current = parse_public_url(url, allowed_origins=origins)
        for redirect_number in range(self._max_redirects + 1):
            remaining = deadline - self._clock()
            if remaining <= 0:
                raise FetchRejected("deadline_exceeded")
            addresses = resolve_public_addresses(self._resolver, current.hostname, timeout=remaining)
            remaining = deadline - self._clock()
            if remaining <= 0:
                raise FetchRejected("deadline_exceeded")
            try:
                response = self._transport.open(url=current, pinned_ip=addresses[0],
                                                tls_server_name=current.hostname, deadline=deadline)
            except FetchRejected:
                raise
            except Exception as error:
                raise FetchRejected("transport_failed") from error
            try:
                if deadline - self._clock() <= 0:
                    raise FetchRejected("deadline_exceeded")
                connected = ipaddress.ip_address(response.connected_ip).compressed
                if connected != addresses[0] or response.tls_verified is not True:
                    raise FetchRejected("connection_pin_mismatch")
                headers = self._response_headers(response.headers)
                if response.status in {301, 302, 303, 307, 308}:
                    location = headers.get("location")
                    if location is None or redirect_number >= self._max_redirects:
                        raise FetchRejected("redirect_rejected")
                    next_url = urljoin(current.url, location)
                    current = parse_public_url(next_url, allowed_origins=origins)
                    continue
                if response.status != 200:
                    raise FetchRejected("http_status_rejected")
                if headers.get("content-encoding", "identity").lower() not in {"identity", ""}:
                    raise FetchRejected("content_encoding_rejected")
                content_length = self._content_length(headers, max_bytes)
                if expected_bytes is not None and content_length is not None and content_length != expected_bytes:
                    raise FetchRejected("asset_version_mismatch")
                etag = headers.get("etag")
                if expected_etag is not None and etag != expected_etag:
                    raise FetchRejected("asset_version_mismatch")
                chunks: list[bytes] | None = [] if sink is None else None
                digest = hashlib.sha256()
                total = 0
                while True:
                    remaining = deadline - self._clock()
                    if remaining <= 0:
                        raise FetchRejected("deadline_exceeded")
                    chunk = response.read(min(CHUNK_BYTES, max_bytes - total + 1))
                    if deadline - self._clock() <= 0:
                        raise FetchRejected("deadline_exceeded")
                    if not isinstance(chunk, bytes):
                        raise FetchRejected("invalid_response")
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > max_bytes or (content_length is not None and total > content_length):
                        raise FetchRejected("response_too_large")
                    if expected_bytes is not None and total > expected_bytes:
                        raise FetchRejected("asset_version_mismatch")
                    digest.update(chunk)
                    if sink is None:
                        chunks.append(chunk)
                    else:
                        try:
                            written = sink.write(chunk)
                        except Exception as error:
                            raise FetchRejected("staging_write_failed") from error
                        if written != len(chunk):
                            raise FetchRejected("staging_write_failed")
                if content_length is not None and total != content_length:
                    raise FetchRejected("truncated_response")
                if expected_bytes is not None and total != expected_bytes:
                    raise FetchRejected("asset_version_mismatch")
                content_sha256 = digest.hexdigest()
                if expected_sha256 is not None and content_sha256 != expected_sha256:
                    raise FetchRejected("asset_hash_mismatch")
                body = b"".join(chunks) if chunks is not None else None
                return FetchResult(body, total, content_sha256,
                                   headers.get("content-type", "application/octet-stream"), etag)
            finally:
                try:
                    response.close()
                except OSError:
                    pass
        raise FetchRejected("redirect_rejected")

    @staticmethod
    def _response_headers(headers: tuple[tuple[str, str], ...]) -> dict[str, str]:
        return response_headers(headers)

    @staticmethod
    def _content_length(headers: dict[str, str], maximum: int) -> int | None:
        return content_length(headers, maximum)


def response_headers(headers: tuple[tuple[str, str], ...],
                     *, only: frozenset[str] | None = None) -> dict[str, str]:
    """Fold response headers, rejecting duplicates and unsafe values.

    ``only`` limits the check to the headers a caller reads: podcast hosts
    repeat others, such as ``Set-Cookie`` and ``Vary``.
    """
    values: dict[str, str] = {}
    for name, value in headers:
        key = name.lower()
        if only is not None and key not in only:
            continue
        if key in values or "\r" in value or "\n" in value:
            raise FetchRejected("invalid_response_headers")
        values[key] = value.strip()
    if "content-length" in values and "transfer-encoding" in values:
        raise FetchRejected("invalid_response_headers")
    if "transfer-encoding" in values and values["transfer-encoding"].lower() != "chunked":
        raise FetchRejected("invalid_response_headers")
    return values


def content_length(headers: dict[str, str], maximum: int) -> int | None:
    """Return a bounded declared response size; reject oversized or malformed values."""
    value = headers.get("content-length")
    if value is None:
        return None
    if not value.isascii() or not value.isdigit() or len(value) > 19:
        raise FetchRejected("invalid_content_length")
    size = int(value)
    if size > maximum:
        raise FetchRejected("response_too_large")
    return size
