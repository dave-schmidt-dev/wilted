"""Parity checks for the shared synthetic RSS and media vectors."""

from __future__ import annotations

import hashlib
import unittest
import xml.etree.ElementTree as ET
from urllib.parse import urlsplit

from Server.fixture import load_fixture
from Server.identity import (
    canonical_https_url,
    derive_article_feed,
    derive_article_url,
    derive_downloaded_revision,
    derive_podcast_episode,
    derive_podcast_feed,
    derive_podcast_revision,
    normalize_rss_guid,
)


class CloudIdentityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.fixture = load_fixture()
        cls.input = cls.fixture["input"]
        cls.expected = cls.fixture["expected"]
        cls.vectors = {item["name"]: item for item in cls.input["identityVectors"]}
        cls.expected_vectors = {item["name"]: item for item in cls.expected["identityVectors"]}

    @staticmethod
    def parse_synthetic_item(xml: str) -> tuple[str | None, str]:
        """Read only the bounded RSS shape stored in the synthetic fixture."""
        upper = xml.upper()
        if "<!DOCTYPE" in upper or "<!ENTITY" in upper or not xml.startswith("<rss"):
            raise ValueError("fixture XML must be a synthetic RSS document")
        root = ET.fromstring(xml)
        items = root.findall("./channel/item")
        if root.tag != "rss" or len(items) != 1:
            raise ValueError("fixture RSS must contain exactly one item")
        item = items[0]
        guid = item.find("guid")
        enclosure = item.find("enclosure")
        if enclosure is None or not enclosure.attrib.get("url"):
            raise ValueError("fixture RSS item must contain an enclosure URL")
        duration_tags = [child for child in item if child.tag.rsplit("}", 1)[-1] == "duration"]
        if duration_tags and len(duration_tags) != 1:
            raise ValueError("fixture RSS duration namespace is ambiguous")
        return (guid.text if guid is not None else None), enclosure.attrib["url"]

    def test_all_shared_xml_vectors_match_the_independent_identity(self) -> None:
        self.assertEqual(set(self.vectors), set(self.expected_vectors))
        for name, vector in self.vectors.items():
            with self.subTest(vector=name):
                expected = self.expected_vectors[name]
                guid, enclosure_url = self.parse_synthetic_item(vector["xml"])
                feed_url = canonical_https_url(vector["feedURL"])
                self.assertEqual(feed_url, expected["canonicalFeedURL"])
                self.assertEqual(derive_podcast_feed(vector["feedURL"]), expected["feedID"])
                self.assertEqual(canonical_https_url(enclosure_url), expected["canonicalEnclosureURL"])
                normalized_guid = normalize_rss_guid(guid) if guid is not None else None
                self.assertEqual(normalized_guid, expected["normalizedGUID"])
                self.assertEqual(
                    derive_podcast_episode(vector["feedURL"], guid, enclosure_url), expected["itemID"]
                )
                self.assertTrue(urlsplit(feed_url).hostname.endswith(".example.test"))

    def test_guid_feed_and_enclosure_churn_rules_are_explicit(self) -> None:
        expected = self.expected_vectors
        self.assertEqual(expected["guid-canonical"]["feedID"], expected["guid-churn"]["feedID"])
        self.assertEqual(expected["guid-canonical"]["itemID"], expected["guid-churn"]["itemID"])
        self.assertNotEqual(
            expected["guid-canonical"]["canonicalEnclosureURL"],
            expected["guid-churn"]["canonicalEnclosureURL"],
        )
        self.assertNotEqual(expected["guid-canonical"]["itemID"], expected["guid-other-feed"]["itemID"])
        self.assertNotEqual(expected["fallback-one"]["itemID"], expected["fallback-churn"]["itemID"])
        self.assertNotEqual(expected["guid-canonical"]["feedID"], expected["query-changed"]["feedID"])
        self.assertNotEqual(expected["guid-canonical"]["itemID"], expected["query-changed"]["itemID"])

    def test_url_canonicalization_matches_foundation_vectors(self) -> None:
        vectors = {
            "https://A.Example.test:443/café?a=é": "https://a.example.test/caf%C3%A9?a=%C3%A9",
            "https://a.example.test/empty?#x": "https://a.example.test/empty?",
            "https://a.example.test/c%2fX?name=hi&v=20#frag": "https://a.example.test/c%2fX?name=hi&v=20",
            "https://a.example.test/with space?a=x y": "https://a.example.test/with%20space?a=x%20y",
            'https://a.example.test/quote"<tag>?q=class[1]|name': "https://a.example.test/quote%22%3Ctag%3E?q=class%5B1%5D%7Cname",
            "https://a.example.test/a!$&'()*+,;=:@/next?q=!$&'()*+,;=:@/?": "https://a.example.test/a!$&'()*+,;=:@/next?q=!$&'()*+,;=:@/?",
            "HTTPS://[2001:DB8::1]:0443/a": "https://[2001:db8::1]/a",
            "HTTPS://[v1.CAFE]/a": "https://[v1.cafe]/a",
            "https://a.example.test:00080/a": "https://a.example.test:80/a",
        }
        for value, expected in vectors.items():
            with self.subTest(value=value):
                self.assertEqual(canonical_https_url(value), expected)

    def test_article_and_podcast_namespaces_and_verified_revisions_do_not_collide(self) -> None:
        namespace = self.expected["namespace"]
        self.assertEqual(derive_article_feed(self.input["articleFeedURL"]), namespace["articleFeedID"])
        self.assertEqual(derive_podcast_feed(self.input["articleFeedURL"]), namespace["podcastFeedID"])
        self.assertNotEqual(namespace["articleFeedID"], namespace["podcastFeedID"])
        enclosure = self.expected_vectors["guid-canonical"]["canonicalEnclosureURL"]
        self.assertEqual(derive_article_url(enclosure), namespace["articleEnclosureID"])

        item_id = self.expected_vectors["guid-canonical"]["itemID"]
        revisions: dict[str, str] = {}
        for name, spec in self.input["mediaExamples"].items():
            expected = self.expected["mediaExamples"][name]
            data = spec["utf8"].encode("utf-8")
            content_hash = "sha256:" + hashlib.sha256(data).hexdigest()
            self.assertEqual(len(data), expected["byteCount"])
            self.assertEqual(content_hash, expected["contentHash"])
            revision = derive_podcast_revision(item_id, content_hash)
            self.assertEqual(revision, expected["revisionID"])
            revisions[name] = revision
        self.assertNotEqual(revisions["primary"], revisions["changed"])
        self.assertNotEqual(revisions["primary"], derive_downloaded_revision(self.expected["mediaExamples"]["primary"]["contentHash"]))
        self.assertNotEqual(
            derive_podcast_revision(
                self.expected_vectors["guid-other-feed"]["itemID"],
                self.expected["mediaExamples"]["primary"]["contentHash"],
            ),
            revisions["primary"],
        )

    def test_identity_helpers_reject_invalid_guid_and_unverified_hashes(self) -> None:
        for value in (" \n ", "bad\x00guid", "bad\u202eguid"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                normalize_rss_guid(value)
        with self.assertRaises(ValueError):
            derive_podcast_revision("item-example", "sha256:" + "A" * 64)
        with self.assertRaises(ValueError):
            canonical_https_url("http://podcasts.example.test/feed.xml")
        for value in (
            "https://a.example.test/c%2fafé",
            "https://a.example.test/?x=%2f&y=é",
            "https://a.example.test/%3f space",
            'https://a.example.test/a"%2f',
            "https://a.example.test/bad%",
            "https://café.example.test/feed",
            "https://xn--x.com/feed",
            "https://user@example.test/feed",
            " https://a.example.test/feed",
            "https://a.example to/feed",
            "https://a.example.test/a\\b",
            "https://[2001:db8::zz]/feed",
            "https://127.000.0.1/feed",
            "https://a.example.test/feed\n",
            "https://a.example.test/feed\x00",
        ):
            with self.subTest(value=value), self.assertRaises(ValueError):
                canonical_https_url(value)


if __name__ == "__main__":
    unittest.main(verbosity=2)
