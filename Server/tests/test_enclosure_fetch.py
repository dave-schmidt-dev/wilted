"""Offline bounded enclosure download checks with fake DNS and TLS transports."""

from __future__ import annotations

import hashlib
import threading
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from Server import fetch
from Server.enclosure_fetch import EnclosureFetcher, FetchedEnclosure
from Server.public_fetch import FetchRejected, parse_enclosure_url, resolve_public_addresses


class FakeResolver:
    def __init__(self, answers: dict[str, list[str]]) -> None:
        self.answers = answers
        self.calls: list[str] = []

    def resolve(self, hostname: str, *, timeout: float) -> list[str]:
        self.calls.append(hostname)
        return list(self.answers[hostname])


class FakeResponse:
    def __init__(self, status: int, headers: tuple[tuple[str, str], ...], body: bytes,
                 *, connected_ip: str = "93.184.216.34", tls_verified: bool = True,
                 on_read=None) -> None:
        self.status = status
        self.headers = headers
        self.body = body
        self.connected_ip = connected_ip
        self.tls_verified = tls_verified
        self.position = 0
        self.closed = False
        self.read_calls = 0
        self.on_read = on_read

    def read(self, size: int) -> bytes:
        self.read_calls += 1
        if self.on_read is not None:
            self.on_read()
        part = self.body[self.position:self.position + size]
        self.position += len(part)
        return part

    def close(self) -> None:
        self.closed = True


class FakeTransport:
    def __init__(self, *responses: FakeResponse) -> None:
        self.responses = list(responses)
        self.calls: list[dict[str, object]] = []

    def open(self, **kwargs) -> FakeResponse:
        self.calls.append(kwargs)
        return self.responses.pop(0)


MP3_BODY = b"ID3\x04\x00\x00\x00\x00\x00\x00" + bytes(range(32))


def _ok(body: bytes = MP3_BODY, **kwargs) -> FakeResponse:
    return FakeResponse(200, (("content-type", "audio/mpeg"),
                              ("content-length", str(len(body)))), body, **kwargs)


class EnclosureFetchTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = 0.0
        self.clock = lambda: self.now
        self.temporary = TemporaryDirectory(prefix="wilted-enclosure-test-")
        self.addCleanup(self.temporary.cleanup)
        self.destination = Path(self.temporary.name) / "downloaded.mp3"

    def fetcher(self, resolver, transport, **kwargs) -> EnclosureFetcher:
        return EnclosureFetcher(resolver=resolver, transport=transport,
                                clock=self.clock, **kwargs)

    def test_seven_redirects_keep_query_and_report_served_sha256(self) -> None:
        resolver = FakeResolver({"media.example.org": ["93.184.216.34"]})
        targets = [f"/hop{index}.mp3?sig=keep&n={index}" for index in range(8)]
        responses = [
            FakeResponse(302, (("Location", f"https://media.example.org{targets[index + 1]}"),), b"")
            for index in range(7)
        ] + [_ok()]

        class CheckingTransport(FakeTransport):
            def open(self, **kwargs):
                self.calls.append(kwargs)
                expected = targets[len(self.calls) - 1]
                if kwargs["url"].target != expected:
                    return FakeResponse(403, (("content-length", "0"),), b"")
                return self.responses.pop(0)

        transport = CheckingTransport(*responses)
        result = self.fetcher(resolver, transport).fetch(
            "https://media.example.org/hop0.mp3?sig=keep&n=0", self.destination)
        self.assertIsInstance(result, FetchedEnclosure)
        self.assertEqual(result.byte_count, len(MP3_BODY))
        self.assertEqual(result.sha256, hashlib.sha256(MP3_BODY).hexdigest())
        self.assertEqual(self.destination.read_bytes(), MP3_BODY)
        self.assertEqual(len(transport.calls), 8)
        self.assertTrue(all(call["tls_server_name"] == "media.example.org"
                            for call in transport.calls))
        self.assertTrue(all(response.closed for response in responses))

    def test_pinned_client_sends_the_full_query_target(self) -> None:
        response_bytes = b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nbody"
        sent: bytearray = bytearray()

        class FakeRaw:
            closed = False

            def getpeername(self):
                return ("93.184.216.34", 443)

            def close(self):
                self.closed = True

        class FakeSecure:
            def __init__(self) -> None:
                self.position = 0
                self.closed = False

            def do_handshake(self) -> None:
                pass

            def setblocking(self, _flag: bool) -> None:
                pass

            def send(self, data: bytes) -> int:
                sent.extend(data)
                return len(data)

            def recv_into(self, buffer) -> int:
                part = response_bytes[self.position:self.position + len(buffer)]
                buffer[:len(part)] = part
                self.position += len(part)
                return len(part)

            def close(self) -> None:
                self.closed = True

        secure = FakeSecure()

        class FakeContext:
            def wrap_socket(self, raw, *, server_hostname: str, do_handshake_on_connect: bool):
                self.server_hostname = server_hostname
                return secure

        raw = FakeRaw()
        context = FakeContext()
        with patch.object(fetch.socket, "create_connection", return_value=raw), \
                patch.object(fetch.ssl, "create_default_context", return_value=context):
            client = fetch.PinnedHTTPSClient(max_deadline_seconds=600.0)
            url = parse_enclosure_url("https://media.example.org/a.mp3?sig=keep&n=1")
            response = client.open(url=url, pinned_ip="93.184.216.34",
                                   tls_server_name="media.example.org",
                                   deadline=time.monotonic() + 5.0)
            try:
                self.assertEqual(response.read(4), b"body")
            finally:
                response.close()
        self.assertTrue(bytes(sent).startswith(
            b"GET /a.mp3?sig=keep&n=1 HTTP/1.1\r\n"))
        self.assertIn(b"Host: media.example.org\r\n", bytes(sent))

    def test_download_past_45_seconds_finishes_but_past_deadline_fails(self) -> None:
        resolver = FakeResolver({"media.example.org": ["93.184.216.34"]})

        def advance() -> None:
            self.now += 30.0

        response = _ok(on_read=advance)
        result = self.fetcher(resolver, FakeTransport(response)).fetch(
            "https://media.example.org/e.mp3?sig=keep", self.destination)
        self.assertGreater(self.now, 45.0)
        self.assertEqual(result.byte_count, len(MP3_BODY))
        self.assertTrue(response.closed)

        def overrun() -> None:
            self.now += 700.0

        second = Path(self.temporary.name) / "slow.mp3"
        with self.assertRaisesRegex(FetchRejected, "deadline_exceeded"):
            self.fetcher(resolver, FakeTransport(_ok(on_read=overrun))).fetch(
                "https://media.example.org/e.mp3?sig=keep", second)
        self.assertFalse(second.exists())

    def test_private_loopback_link_local_and_metadata_redirects_refused(self) -> None:
        resolver = FakeResolver({"media.example.org": ["93.184.216.34"],
                                 "evil.example.org": ["169.254.169.254"],
                                 "private.example.org": ["10.0.0.7"],
                                 "loop.example.org": ["127.0.0.1"]})
        locations = (
            "https://127.0.0.1/x.mp3",
            "https://[::1]/x.mp3",
            "https://169.254.169.254/latest/meta-data",
            "https://metadata.google.internal/x",
            "https://evil.example.org/x.mp3",
            "https://private.example.org/x.mp3",
            "https://loop.example.org/x.mp3",
        )
        for index, location in enumerate(locations):
            with self.subTest(location=location):
                redirect = FakeResponse(302, (("Location", location),), b"")
                transport = FakeTransport(redirect)
                target = Path(self.temporary.name) / f"redirect-{index}.mp3"
                with self.assertRaises(FetchRejected):
                    self.fetcher(resolver, transport).fetch(
                        "https://media.example.org/e.mp3?sig=keep", target)
                self.assertEqual(len(transport.calls), 1)
                self.assertTrue(redirect.closed)
                self.assertFalse(target.exists())

    def test_ipv4_is_preferred_for_dual_stack_and_stalled_lookup_is_bounded(self) -> None:
        resolver = FakeResolver({"media.example.org": ["2606:4700:4700::1111",
                                                       "93.184.216.34"]})
        transport = FakeTransport(_ok(connected_ip="93.184.216.34"))
        self.fetcher(resolver, transport).fetch(
            "https://media.example.org/e.mp3?sig=keep", self.destination)
        self.assertEqual(transport.calls[0]["pinned_ip"], "93.184.216.34")
        self.assertEqual(resolver.calls, ["media.example.org"])

        release = threading.Event()

        class StalledResolver:
            def resolve(self, hostname: str, *, timeout: float) -> list[str]:
                release.wait(2.0)
                return ["93.184.216.34"]

        started = time.monotonic()
        try:
            with self.assertRaises(FetchRejected):
                resolve_public_addresses(StalledResolver(), "media.example.org", timeout=0.05)
            self.assertLess(time.monotonic() - started, 0.8)
        finally:
            release.set()

    def test_redirect_limit_and_bad_media_reject_without_leaving_a_file(self) -> None:
        resolver = FakeResolver({"media.example.org": ["93.184.216.34"]})
        responses = [FakeResponse(302, (("Location", "/next.mp3?sig=keep"),), b"")
                     for _ in range(11)]
        with self.assertRaisesRegex(FetchRejected, "redirect_rejected"):
            self.fetcher(resolver, FakeTransport(*responses)).fetch(
                "https://media.example.org/start.mp3?sig=keep", self.destination)
        self.assertFalse(self.destination.exists())

        wrong_type = FakeResponse(200, (("content-type", "audio/mp4"),
                                        ("content-length", str(len(MP3_BODY)))), MP3_BODY)
        with self.assertRaisesRegex(FetchRejected, "unsupported_media_type"):
            self.fetcher(resolver, FakeTransport(wrong_type)).fetch(
                "https://media.example.org/e.mp3", self.destination)
        html = b"<html>not mp3</html>"
        wrong_body = FakeResponse(200, (("content-type", "audio/mpeg"),
                                        ("content-length", str(len(html)))), html)
        with self.assertRaisesRegex(FetchRejected, "unsupported_media_type"):
            self.fetcher(resolver, FakeTransport(wrong_body)).fetch(
                "https://media.example.org/e.mp3", self.destination)
        self.assertFalse(self.destination.exists())

    def test_enclosure_parser_keeps_signed_query_but_rejects_unsafe_forms(self) -> None:
        parsed = parse_enclosure_url("https://media.example.org/a.mp3?sig=abc%20def")
        self.assertEqual(parsed.path, "/a.mp3")
        self.assertEqual(parsed.query, "sig=abc%20def")
        self.assertEqual(parsed.target, "/a.mp3?sig=abc%20def")
        for value in ("http://media.example.org/a.mp3?sig=x",
                      "https://user:pass@media.example.org/a.mp3?sig=x",
                      "https://media.example.org:8443/a.mp3?sig=x",
                      "https://127.0.0.1/a.mp3?sig=x"):
            with self.subTest(value=value), self.assertRaises(FetchRejected):
                parse_enclosure_url(value)

    def test_enclosure_parser_accepts_forms_real_hosts_redirect_to(self) -> None:
        cases = {
            "https://media.example.org:443/a.mp3?sig=x": "/a.mp3?sig=x",
            "https://Media.Example.org/a.mp3?sig=x#t=0": "/a.mp3?sig=x",
            "https://media.example.org/play/1/https%3A%2F%2Fcdn.example%2Fa.mp3":
                "/play/1/https%3A%2F%2Fcdn.example%2Fa.mp3",
        }
        for value, target in cases.items():
            with self.subTest(value=value):
                parsed = parse_enclosure_url(value)
                self.assertEqual((parsed.hostname, parsed.target), ("media.example.org", target))

    def test_repeated_unused_headers_and_loose_media_types_are_accepted(self) -> None:
        resolver = FakeResolver({"media.example.org": ["93.184.216.34"]})
        length = ("content-length", str(len(MP3_BODY)))
        response = FakeResponse(200, (("content-type", "application/octet-stream"), length,
                                      ("set-cookie", "a=1"), ("set-cookie", "b=2")), MP3_BODY)
        fetched = self.fetcher(resolver, FakeTransport(response)).fetch(
            "https://media.example.org/e.mp3", self.destination)
        self.assertEqual(fetched.byte_count, len(MP3_BODY))
        self.destination.unlink()
        repeated = FakeResponse(200, (("content-type", "audio/mpeg"), length, length), MP3_BODY)
        with self.assertRaisesRegex(FetchRejected, "invalid_response_headers"):
            self.fetcher(resolver, FakeTransport(repeated)).fetch(
                "https://media.example.org/e.mp3", self.destination)


if __name__ == "__main__":
    unittest.main(verbosity=2)
