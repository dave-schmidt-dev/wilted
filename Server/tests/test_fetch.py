"""Pinned fetch, redirect, byte-limit and deadline checks use only local fakes."""

from __future__ import annotations

import unittest
import hashlib
import io

from Server.fetch import FetchPolicy, PublicFetcher
from Server.public_fetch import FetchRejected


class FakeResolver:
    def __init__(self, answers: dict[str, list[str]]) -> None:
        self.answers = answers
        self.calls: list[str] = []

    def resolve(self, hostname: str, *, timeout: float) -> list[str]:
        if timeout <= 0:
            raise TimeoutError("fixture deadline")
        self.calls.append(hostname)
        return list(self.answers[hostname])


class FakeResponse:
    def __init__(self, status: int, headers: tuple[tuple[str, str], ...], body: bytes,
                 *, connected_ip: str = "1.1.1.1", tls_verified: bool = True,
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


class PublicFetcherTests(unittest.TestCase):
    def setUp(self) -> None:
        self.feed_id = "feed-fixture"
        self.policy = FetchPolicy(frozenset({"https://feeds.example.org", "https://cdn.example.org"}),
                                  frozenset({"https://media.example.org"}))
        self.now = 10.0

        def clock() -> float:
            return self.now

        self.clock = clock

    def fetcher(self, resolver: FakeResolver, transport: FakeTransport, **kwargs) -> PublicFetcher:
        return PublicFetcher(policies={self.feed_id: self.policy}, resolver=resolver, transport=transport,
                             clock=self.clock, **kwargs)

    def test_each_redirect_resolves_and_pins_an_allowlisted_origin(self) -> None:
        resolver = FakeResolver({"feeds.example.org": ["8.8.8.8", "1.1.1.1"],
                                 "cdn.example.org": ["9.9.9.9"]})
        redirect = FakeResponse(302, (("Location", "https://cdn.example.org/feed.xml"),), b"")
        final = FakeResponse(200, (("Content-Length", "9"), ("Content-Type", "application/rss+xml"),
                                   ("ETag", '"v1"')), b"<rss/>abc", connected_ip="9.9.9.9")
        transport = FakeTransport(redirect, final)
        result = self.fetcher(resolver, transport).fetch(
            feed_id=self.feed_id, resource="feed", url="https://feeds.example.org/feed.xml"
        )
        self.assertEqual(result.body, b"<rss/>abc")
        self.assertEqual(result.byte_count, 9)
        self.assertEqual(result.content_sha256, hashlib.sha256(b"<rss/>abc").hexdigest())
        self.assertEqual(result.etag, '"v1"')
        self.assertEqual(resolver.calls, ["feeds.example.org", "cdn.example.org"])
        self.assertEqual(transport.calls[0]["pinned_ip"], "1.1.1.1")
        self.assertEqual(transport.calls[1]["tls_server_name"], "cdn.example.org")
        self.assertTrue(redirect.closed and final.closed)

    def test_private_redirect_is_rejected_before_a_second_connection(self) -> None:
        resolver = FakeResolver({"feeds.example.org": ["1.1.1.1"]})
        redirect = FakeResponse(302, (("location", "https://127.0.0.1/private"),), b"")
        transport = FakeTransport(redirect)
        with self.assertRaises(FetchRejected):
            self.fetcher(resolver, transport).fetch(feed_id=self.feed_id, resource="feed",
                                                    url="https://feeds.example.org/feed.xml")
        self.assertEqual(len(transport.calls), 1)
        self.assertTrue(redirect.closed)

    def test_mixed_dns_and_pin_or_tls_mismatch_deny_before_body(self) -> None:
        mixed = FakeResolver({"feeds.example.org": ["1.1.1.1", "10.0.0.1"]})
        unused = FakeTransport(FakeResponse(200, (), b"secret fixture bytes"))
        with self.assertRaises(FetchRejected):
            self.fetcher(mixed, unused).fetch(feed_id=self.feed_id, resource="feed",
                                               url="https://feeds.example.org/feed.xml")
        self.assertEqual(unused.calls, [])

        for response in (FakeResponse(200, (), b"data", connected_ip="8.8.8.8"),
                         FakeResponse(200, (), b"data", tls_verified=False)):
            transport = FakeTransport(response)
            with self.assertRaises(FetchRejected):
                self.fetcher(FakeResolver({"feeds.example.org": ["1.1.1.1"]}), transport).fetch(
                    feed_id=self.feed_id, resource="feed", url="https://feeds.example.org/feed.xml"
                )
            self.assertEqual(response.read_calls, 0)

    def test_oversize_and_duplicate_response_headers_are_rejected(self) -> None:
        oversized = FakeResponse(200, (("content-length", "100"),), b"unused")
        transport = FakeTransport(oversized)
        with self.assertRaises(FetchRejected):
            self.fetcher(FakeResolver({"feeds.example.org": ["1.1.1.1"]}), transport,
                         feed_max_bytes=4).fetch(feed_id=self.feed_id, resource="feed",
                                                 url="https://feeds.example.org/feed.xml")
        self.assertEqual(oversized.read_calls, 0)
        duplicate = FakeResponse(200, (("content-length", "4"), ("Content-Length", "4")), b"data")
        with self.assertRaises(FetchRejected):
            self.fetcher(FakeResolver({"feeds.example.org": ["1.1.1.1"]}), FakeTransport(duplicate)).fetch(
                feed_id=self.feed_id, resource="feed", url="https://feeds.example.org/feed.xml"
            )

    def test_stream_and_deadline_caps_hold_when_content_length_is_missing(self) -> None:
        oversized = FakeResponse(200, (), b"12345")
        with self.assertRaises(FetchRejected):
            self.fetcher(FakeResolver({"feeds.example.org": ["1.1.1.1"]}), FakeTransport(oversized),
                         feed_max_bytes=4).fetch(feed_id=self.feed_id, resource="feed",
                                                 url="https://feeds.example.org/feed.xml")

        def slow_read() -> None:
            self.now += 2.0

        slow = FakeResponse(200, (), b"data", on_read=slow_read)
        with self.assertRaises(FetchRejected):
            self.fetcher(FakeResolver({"feeds.example.org": ["1.1.1.1"]}), FakeTransport(slow),
                         deadline_seconds=1.0).fetch(feed_id=self.feed_id, resource="feed",
                                                     url="https://feeds.example.org/feed.xml")

    def test_asset_uses_caller_owned_stream_and_verifies_final_digest(self) -> None:
        body = b"synthetic asset"
        response = FakeResponse(200, (("content-length", str(len(body))), ("etag", '"v3"')), body,
                                connected_ip="8.8.8.8")
        sink = io.BytesIO()
        result = self.fetcher(FakeResolver({"media.example.org": ["8.8.8.8"]}), FakeTransport(response)).fetch(
            feed_id=self.feed_id, resource="asset", url="https://media.example.org/audio.mp3",
            sink=sink, expected_etag='"v3"', expected_sha256=hashlib.sha256(body).hexdigest(),
            expected_bytes=len(body),
        )
        self.assertIsNone(result.body)
        self.assertEqual(sink.getvalue(), body)
        self.assertEqual(result.byte_count, len(body))

    def test_asset_mismatch_fails_after_staging_without_claiming_success(self) -> None:
        body = b"synthetic asset"
        sink = io.BytesIO()
        response = FakeResponse(200, (("content-length", str(len(body))), ("etag", '"changed"')), body,
                                connected_ip="8.8.8.8")
        with self.assertRaises(FetchRejected):
            self.fetcher(FakeResolver({"media.example.org": ["8.8.8.8"]}), FakeTransport(response)).fetch(
                feed_id=self.feed_id, resource="asset", url="https://media.example.org/audio.mp3",
                sink=sink, expected_etag='"expected"', expected_sha256=hashlib.sha256(body).hexdigest(),
                expected_bytes=len(body),
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
