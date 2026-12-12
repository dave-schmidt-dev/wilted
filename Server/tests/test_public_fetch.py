"""URL and DNS policy denies unsafe destinations before transport access."""

from __future__ import annotations

import unittest

from Server.public_fetch import FetchRejected, parse_public_url, resolve_public_addresses


class FakeResolver:
    def __init__(self, answers: list[str]) -> None:
        self.answers = answers
        self.calls: list[str] = []

    def resolve(self, hostname: str, *, timeout: float) -> list[str]:
        if timeout <= 0:
            raise TimeoutError("fixture deadline")
        self.calls.append(hostname)
        return list(self.answers)


class PublicDestinationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.origins = frozenset({"https://feeds.example.org"})

    def test_public_origin_requires_canonical_https_url_without_credentials(self) -> None:
        value = parse_public_url("https://feeds.example.org/show/feed.xml", allowed_origins=self.origins)
        self.assertEqual(value.origin, "https://feeds.example.org")
        self.assertEqual(value.path, "/show/feed.xml")
        denied = (
            "http://feeds.example.org/feed.xml",
            "https://127.0.0.1/feed.xml",
            "https://2130706433/feed.xml",
            "https://0x7f.0.0.1/feed.xml",
            "https://[::1]/feed.xml",
            "https://localhost/feed.xml",
            "https://private.localhost/feed.xml",
            "https://service.internal/feed.xml",
            "https://service.home.arpa/feed.xml",
            "https://user:pass@feeds.example.org/feed.xml",
            "https://feeds.example.org:/feed.xml",
            "https://feeds.example.org:443/feed.xml",
            "https://feeds.example.org:8443/feed.xml",
            "https://feeds.example.org/feed.xml?token=secret",
            "https://feeds.example.org/feed.xml?",
            "https://feeds.example.org/token/value/feed.xml",
            "https://feeds.example.org/token=example/feed.xml",
            "https://feeds.example.org/api-key/value/feed.xml",
            "https://feeds.example.org/api_key/value/feed.xml",
            "https://feeds.example.org/private-feed/x.xml",
            "https://feeds.example.org/myapikey/x.xml",
            "https://feeds.example.org/%70rivate-feed/x.xml",
            "https://feeds.example.org/a%70ikey/file.xml",
            "https://feeds.example.org/p%61ssword.xml",
            "https://feeds.example.org/the-secret-history/feed.xml",
            "https://feeds.example.org/%2e%2e/token/feed.xml",
            "https://feeds.example.org/%252fprivate/feed.xml",
            "https://feeds.example.org/feed%3fsecret.xml",
            "https://feeds.example.org/feed%23secret.xml",
            "https://feeds%2eexample.org/feed.xml",
            "https://feeds.example.org/feed.xml#fragment",
            "https://fееds.example.org/feed.xml",
        )
        for url in denied:
            with self.subTest(url="unsafe URL"):
                with self.assertRaises(FetchRejected):
                    parse_public_url(url, allowed_origins=self.origins)
        for path in ("open-history/feed.xml", "keynote/talk.xml"):
            with self.subTest(path=path):
                self.assertEqual(
                    parse_public_url(f"https://feeds.example.org/{path}", allowed_origins=self.origins).path,
                    f"/{path}",
                )

    def test_dns_rejects_empty_mixed_and_non_global_answers(self) -> None:
        for answers in ([], ["1.1.1.1", "127.0.0.1"], ["::1"], ["fec0::1"],
                        ["192.168.1.2"], ["not-an-ip"], [1], ["fe80::1%en0"],
                        ["64:ff9b::a00:1"], ["64:ff9b::808:808"],
                        ["64:ff9b:1::808:808"], ["2002:0808:0808::"], ["2001::1"],
                        ["::ffff:8.8.8.8"], ["1.1.1.1", "::ffff:8.8.8.8"]):
            with self.subTest(answer_count=len(answers)), self.assertRaises(FetchRejected):
                resolve_public_addresses(FakeResolver(answers), "feeds.example.org", timeout=1)
        resolved = resolve_public_addresses(FakeResolver(["8.8.8.8", "1.1.1.1"]),
                                            "feeds.example.org", timeout=1)
        self.assertEqual(resolved, ("1.1.1.1", "8.8.8.8"))

    def test_dns_failure_and_answer_overflow_fail_closed(self) -> None:
        class BrokenResolver:
            def resolve(self, _hostname: str, *, timeout: float) -> list[str]:
                if timeout <= 0:
                    raise TimeoutError("fixture deadline")
                raise OSError("fixture only")

        with self.assertRaises(FetchRejected):
            resolve_public_addresses(BrokenResolver(), "feeds.example.org", timeout=1)
        with self.assertRaises(FetchRejected):
            resolve_public_addresses(FakeResolver(["1.1.1.1"] * 33), "feeds.example.org", timeout=1)

    def test_nonpositive_dns_deadline_is_preserved_without_resolver_calls(self) -> None:
        resolver = FakeResolver(["8.8.8.8"])
        for timeout in (0, -1):
            with self.subTest(timeout=timeout), self.assertRaisesRegex(FetchRejected, "deadline_exceeded"):
                resolve_public_addresses(resolver, "feeds.example.org", timeout=timeout)
        self.assertEqual(resolver.calls, [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
