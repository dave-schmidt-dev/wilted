"""Offline parity and hostile-input checks for the registered podcast parser."""

from __future__ import annotations

import gzip
import unittest
from pathlib import Path

from Server.feed_xml import FeedRejected, MAX_FEED_BYTES, MAX_NOTES_BYTES, parse_feed
from Server.fixture import load_fixture


ASSETS = frozenset({"https://cdn.example.test"})


class FeedXMLTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.fixture = load_fixture()

    def test_shared_xml_vectors_use_stable_ids_across_enclosure_churn(self) -> None:
        expected = {item["name"]: item for item in self.fixture["expected"]["identityVectors"]}
        for vector in self.fixture["input"]["identityVectors"]:
            with self.subTest(name=vector["name"]):
                result = parse_feed(vector["xml"].encode("utf-8"), feed_url=vector["feedURL"],
                                    allowed_enclosure_origins=ASSETS)
                self.assertEqual(len(result.episodes), 1)
                self.assertEqual(result.episodes[0].episode_id, expected[vector["name"]]["itemID"])
                self.assertEqual(result.episodes[0].enclosure_url,
                                 expected[vector["name"]]["canonicalEnclosureURL"])
        self.assertEqual(expected["guid-canonical"]["itemID"], expected["guid-churn"]["itemID"])
        self.assertNotEqual(expected["fallback-one"]["itemID"], expected["fallback-churn"]["itemID"])

    def test_safe_boms_and_wide_signatures_are_decoded_before_parser_creation(self) -> None:
        text = ('<?xml version="1.0" encoding="UTF-16"?><rss><channel><item><guid>x</guid>'
                '<title>Wide</title><enclosure url="https://cdn.example.test/a.mp3"/></item></channel></rss>')
        cases = (
            b"\xef\xbb\xbf" + text.replace("UTF-16", "UTF-8").encode("utf-8"),
            b"\xfe\xff" + text.encode("utf-16-be"),
            b"\xff\xfe" + text.encode("utf-16-le"),
            b"\x00\x00\xfe\xff" + text.replace("UTF-16", "UTF-32").encode("utf-32-be"),
            b"\xff\xfe\x00\x00" + text.replace("UTF-16", "UTF-32").encode("utf-32-le"),
            text.encode("utf-16-be"),
            text.encode("utf-16-le"),
            text.replace("UTF-16", "UTF-32").encode("utf-32-be"),
            text.replace("UTF-16", "UTF-32").encode("utf-32-le"),
        )
        for index, data in enumerate(cases):
            with self.subTest(encoding_case=index):
                self.assertEqual(parse_feed(data, feed_url="https://feeds.example.org/show.xml",
                                            allowed_enclosure_origins=ASSETS).episodes[0].title, "Wide")

    def test_unsupported_contradictory_and_malformed_encodings_fail_closed(self) -> None:
        examples = (
            b'<?xml version="1.0" encoding="UTF-7"?><rss/>',
            b'<?xml version="1.0" encoding="ISO-8859-2"?><rss/>',
            b'<?xml version="1.0" encoding="UTF-8"?><rss/>'.decode().encode("utf-16-le"),
            b'<?xml version="1.0" encoding="UTF-8"?><rss/>'.decode().encode("utf-32-be"),
            b"\xef\xbb\xbf\xc3",
            b"\x00\x00\x00<\x00",
        )
        for index, payload in enumerate(examples):
            with self.subTest(encoding_case=index), self.assertRaises(FeedRejected):
                parse_feed(payload, feed_url="https://feeds.example.org/show.xml",
                           allowed_enclosure_origins=ASSETS)

    def test_comments_and_cdata_may_contain_declaration_decoys(self) -> None:
        xml = ('<!-- <!DOCTYPE rss [<!ENTITY x "bad">]> --><?pi "<!DOCTYPE x>"?>'
               '<rss><channel><item><title><![CDATA[Episode <!ENTITY name>]]></title>'
               '<enclosure url="https://cdn.example.test/a.mp3"/></item></channel></rss>')
        self.assertEqual(parse_feed(xml.encode(), feed_url="https://feeds.example.org/show.xml",
                                    allowed_enclosure_origins=ASSETS).episodes[0].title,
                         "Episode <!ENTITY name>")

    def test_all_dtds_expansion_and_direct_entity_declarations_are_refused(self) -> None:
        bad = (
            b"<!DOCTYPE rss><rss/>",
            b'<!DOCTYPE rss SYSTEM "https://cdn.example.test/x.dtd"><rss/>',
            b'<!DOCTYPE rss [<!ENTITY a "x">]><rss/>',
            b'<!ENTITY x "CANARY"><rss/>',
        )
        for payload in bad:
            with self.subTest(length=len(payload)), self.assertRaises(FeedRejected):
                parse_feed(payload, feed_url="https://feeds.example.org/show.xml",
                           allowed_enclosure_origins=ASSETS)

    def test_decompressed_and_wire_byte_limits_are_both_enforced(self) -> None:
        expanded = b" " * (MAX_FEED_BYTES + 1)
        compressed = gzip.compress(expanded)
        self.assertLess(len(compressed), MAX_FEED_BYTES)
        with self.assertRaisesRegex(FeedRejected, "decompressed_size_limit"):
            parse_feed(compressed, feed_url="https://feeds.example.org/show.xml",
                       allowed_enclosure_origins=ASSETS)
        with self.assertRaisesRegex(FeedRejected, "feed_size_limit"):
            parse_feed(b"x" * (MAX_FEED_BYTES + 1), feed_url="https://feeds.example.org/show.xml",
                       allowed_enclosure_origins=ASSETS)

    def test_namespace_identity_conflicts_and_unapproved_enclosures_are_rejected(self) -> None:
        cases = (
            '<rss xmlns:bad="https://evil.example/ns"><channel><bad:item/></channel></rss>',
            '<rss><channel><item><guid>a</guid><guid>b</guid><enclosure url="https://cdn.example.test/a.mp3"/></item></channel></rss>',
            '<rss><channel><item><title>a</title><title>b</title><enclosure url="https://cdn.example.test/a.mp3"/></item></channel></rss>',
            '<rss><channel><item><guid>x</guid><enclosure url="https://cdn.example.test/a.mp3"/><enclosure url="https://cdn.example.test/b.mp3"/></item></channel></rss>',
            '<rss><channel><item><enclosure url="https://other.example.org/a.mp3"/></item></channel></rss>',
        )
        for xml in cases:
            with self.subTest(case=xml[:24]), self.assertRaises(FeedRejected):
                parse_feed(xml.encode(), feed_url="https://feeds.example.org/show.xml",
                           allowed_enclosure_origins=ASSETS)

    def test_nested_content_enclosure_does_not_replace_item_level_source(self) -> None:
        xml = ('<rss><channel><item><title>Episode</title><enclosure url="https://cdn.example.test/a.mp3"/>'
               '<content:encoded xmlns:content="http://purl.org/rss/1.0/modules/content/">'
               '<enclosure url="https://evil.example.org/b.mp3"/></content:encoded></item></channel></rss>')
        episode = parse_feed(xml.encode(), feed_url="https://feeds.example.org/show.xml",
                             allowed_enclosure_origins=ASSETS).episodes[0]
        self.assertEqual(episode.enclosure_url, "https://cdn.example.test/a.mp3")

    def test_notes_over_budget_are_refused_instead_of_silently_truncated(self) -> None:
        notes = "x" * (MAX_NOTES_BYTES + 1)
        xml = (f'<rss><channel><item><description>{notes}</description>'
               '<enclosure url="https://cdn.example.test/a.mp3"/></item></channel></rss>')
        with self.assertRaisesRegex(FeedRejected, "notes_limit"):
            parse_feed(xml.encode(), feed_url="https://feeds.example.org/show.xml",
                       allowed_enclosure_origins=ASSETS)


if __name__ == "__main__":
    unittest.main(verbosity=2)
