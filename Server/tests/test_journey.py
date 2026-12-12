"""A synthetic publisher and two clients exercise the cloud catalog contract."""

from __future__ import annotations

import base64
import unittest

from Server.fixture import SimulatedConsumer, SyntheticPublisher, load_fixture


class SyntheticCloudJourneyTests(unittest.TestCase):
    def test_changed_catalog_duplicate_polls_and_verified_media_are_shared(self) -> None:
        fixture = load_fixture()
        source = fixture["input"]
        expected = fixture["expected"]
        identity = next(value for value in expected["identityVectors"] if value["name"] == "guid-canonical")
        media = expected["mediaExamples"]["primary"]
        publisher = SyntheticPublisher(fixture, identity["itemID"], media["revisionID"])
        mac = SimulatedConsumer("Mac")
        phone = SimulatedConsumer("phone")

        mac.poll(publisher)
        phone.poll(publisher)
        mac.poll(publisher)
        phone.poll(publisher)
        self.assertEqual(publisher.render_count, 1)

        publisher.advance()
        mac.poll(publisher)
        phone.poll(publisher)
        phone.poll(publisher)
        self.assertEqual(mac.catalog, phone.catalog)
        self.assertEqual(mac.catalog["version"], expected["catalog"]["latestVersion"])
        self.assertEqual(mac.catalog["title"], expected["catalog"]["title"])
        self.assertEqual(mac.catalog["label"], expected["catalog"]["label"])
        self.assertEqual(mac.catalog["cues"], expected["catalog"]["cues"])
        self.assertEqual(mac.catalog["itemID"], expected["catalog"]["itemID"])
        self.assertEqual(mac.catalog["revisionID"], expected["catalog"]["revisionID"])

        expected_bytes = source["mediaExamples"]["primary"]["utf8"].encode("utf-8")
        mac_bytes = mac.download(publisher, content_hash=media["contentHash"], byte_count=media["byteCount"])
        phone_bytes = phone.download(publisher, content_hash=media["contentHash"], byte_count=media["byteCount"])
        self.assertEqual(mac_bytes, phone_bytes)
        self.assertEqual(mac_bytes, expected_bytes)
        self.assertEqual(publisher.render_count, expected["catalog"]["renderCount"])

        byte_range = source["mediaExamples"]["primary"]["range"]
        ranged = publisher.read_range(media["revisionID"], byte_range["start"], byte_range["end"])
        self.assertEqual(base64.b64encode(ranged).decode("ascii"), media["range"]["base64"])
        for start, end in ((-1, 2), (2, 1), (0, len(expected_bytes))):
            with self.subTest(start=start, end=end), self.assertRaises(ValueError):
                publisher.read_range(media["revisionID"], start, end)

        corrupt = expected_bytes + b"corrupt"
        with self.assertRaises(ValueError):
            phone.accept_media(
                corrupt,
                revision_id=media["revisionID"],
                content_hash=media["contentHash"],
                byte_count=media["byteCount"],
            )
        stale = expected["mediaExamples"]["changed"]["revisionID"]
        with self.assertRaises(ValueError):
            publisher.read_media(stale)
        with self.assertRaises(ValueError):
            mac.accept_media(
                expected_bytes,
                revision_id=stale,
                content_hash=media["contentHash"],
                byte_count=media["byteCount"],
            )

    def test_catalog_versions_advance_and_same_version_cannot_change(self) -> None:
        fixture = load_fixture()
        identity = next(value for value in fixture["expected"]["identityVectors"] if value["name"] == "guid-canonical")
        revision = fixture["expected"]["mediaExamples"]["primary"]["revisionID"]
        publisher = SyntheticPublisher(fixture, identity["itemID"], revision)
        consumer = SimulatedConsumer("phone")
        consumer.poll(publisher)
        publisher.advance()
        consumer.poll(publisher)
        self.assertEqual(consumer.catalog["version"], 2)
        with self.assertRaises(ValueError):
            publisher.advance()


if __name__ == "__main__":
    unittest.main(verbosity=2)
