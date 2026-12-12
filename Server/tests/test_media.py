"""Per-range authorization, revocation, and immutable-byte regressions."""

from __future__ import annotations

import hashlib
import io
import json
import sqlite3
import threading
import unittest

from Server.media import LocalObjectRangeReader
from Server.ranges import ByteRange
from Server.tests import test_catalog_delivery
from Server.tests.interop_request import SignedTestClient, encoded_public_key


class MediaAuthorizationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.delivery = test_catalog_delivery.CatalogDeliveryTests(
            "test_catalog_pages_keep_stable_episode_sequence_separate_from_cursor_and_ranges_are_bound",
        )
        self.delivery.setUp()
        self.addCleanup(self.delivery.doCleanups)

    def _media_body(self, *, generation: int | None = None) -> dict:
        revision = self.delivery.revision
        return {"scope": self.delivery.scope, **{key: revision[key] for key in (
            "episodeID", "revisionID", "manifestSHA256", "sha256", "byteCount", "generation", "etag",
        )}, **({"generation": generation} if generation is not None else {})}

    def _range(self, client, *, start: int, end: int):
        value = f"bytes={start}-{end}"
        return self.delivery._request(client, self.delivery.service, "/v1/media", self._media_body(),
                                      byte_range=value, range_header=value)

    def test_enrolled_listener_revocation_blocks_next_chunk_and_other_device_continues(self) -> None:
        delivery = self.delivery
        scope = delivery.scope
        enrolled = SignedTestClient(device_id="ios-enrolled-listener", principal="wilted-ios-app",
                                    scope=scope, issuer=delivery.issuer)
        enrollment = delivery._request(delivery.mac, delivery.service, "/v1/devices/enroll", {
            "scope": scope, "deviceID": enrolled.device_id,
            "publicKey": encoded_public_key(enrolled.private_key), "role": "ios-listener",
        })
        self.assertEqual(enrollment.status, 200)
        self.assertTrue(json.loads(enrollment.body)["accepted"])

        first = self._range(enrolled, start=0, end=15)
        self.assertEqual(first.status, 206)
        self.assertEqual(len(first.body), 16)
        reader = delivery.service._object_reader
        self.assertEqual(reader.bytes_read, 16)

        revoked = delivery._request(delivery.mac, delivery.service, "/v1/devices/revoke", {
            "scope": scope, "deviceID": enrolled.device_id,
        })
        self.assertEqual(revoked.status, 200)
        before_denied_chunk = reader.bytes_read
        denied = self._range(enrolled, start=16, end=31)
        self.assertEqual(denied.status, 401)
        self.assertEqual(reader.bytes_read, before_denied_chunk)

        other_device = self._range(delivery.phone, start=16, end=31)
        self.assertEqual(other_device.status, 206)
        self.assertEqual(len(other_device.body), 16)
        self.assertEqual(reader.bytes_read, before_denied_chunk + 16)

    def test_stale_generation_and_same_length_disk_corruption_send_no_audio_bytes(self) -> None:
        delivery = self.delivery
        reader = delivery.service._object_reader
        stale = delivery._request(delivery.mac, delivery.service, "/v1/media",
                                  self._media_body(generation=7), byte_range="bytes=0-15",
                                  range_header="bytes=0-15")
        self.assertEqual(stale.status, 409)
        self.assertEqual(reader.bytes_read, 0)

        path = delivery.objects.path_for(delivery.revision["objectKey"])
        before_size = path.stat().st_size
        with path.open("r+b") as value:
            original = value.read(1)
            value.seek(0)
            value.write(bytes([original[0] ^ 1]))
            value.flush()
        self.assertEqual(path.stat().st_size, before_size)

        corrupted = self._range(delivery.mac, start=0, end=15)
        self.assertEqual(corrupted.status, 503)
        self.assertEqual(reader.bytes_read, 0)
        self.assertEqual(json.loads(corrupted.body)["errorCode"], "media_unavailable")

    def test_range_validation_reads_no_file_and_object_read_runs_without_sqlite_write_lock(self) -> None:
        delivery = self.delivery
        delegate = delivery.service._object_reader

        class LockCheckingReader:
            def __init__(self) -> None:
                self.calls = 0

            def read(self, **arguments):
                connection = sqlite3.connect(delivery.harness.root / "authority.sqlite3",
                                             timeout=0, isolation_level=None)
                try:
                    connection.execute("BEGIN IMMEDIATE")
                    connection.rollback()
                finally:
                    connection.close()
                self.calls += 1
                return delegate.read(**arguments)

        checking = LockCheckingReader()
        delivery.service._object_reader = checking
        invalid = delivery._request(
            delivery.mac, delivery.service, "/v1/media", self._media_body(),
            byte_range="bytes=0-999", range_header="bytes=0-999",
        )
        self.assertEqual(invalid.status, 416)
        self.assertEqual(checking.calls, 0)
        self.assertEqual(delegate.bytes_read, 0)
        self.assertEqual(delegate.hash_bytes_read, 0)

        allowed = self._range(delivery.mac, start=0, end=15)
        self.assertEqual(allowed.status, 206)
        self.assertEqual(checking.calls, 1)
        self.assertEqual(len(allowed.body), 16)

    def test_delayed_cold_hash_does_not_block_an_unrelated_object(self) -> None:
        delivery = self.delivery
        first_key = "cold-hash-lock-first"
        second_key = "cold-hash-lock-second"
        first_data = b"a" * 96_000
        second_data = b"b" * 128_000
        delivery.objects.put_generation_zero(first_key, io.BytesIO(first_data))
        delivery.objects.put_generation_zero(second_key, io.BytesIO(second_data))
        reader = LocalObjectRangeReader(delivery.object_root)
        first_path = reader._path_for(first_key)
        second_path = reader._path_for(second_key)
        first_hash_started = threading.Event()
        second_hash_started = threading.Event()
        release_first_hash = threading.Event()
        first_finished = threading.Event()
        second_finished = threading.Event()
        results = {}
        errors = []
        original_verify = reader._verify_digest

        def delayed_verify(descriptor, path, before_fd, expected_length, expected_sha256):
            if path == first_path:
                first_hash_started.set()
                if not release_first_hash.wait(timeout=3):
                    raise RuntimeError("first hash release timed out")
            elif path == second_path:
                second_hash_started.set()
            return original_verify(descriptor, path, before_fd, expected_length, expected_sha256)

        reader._verify_digest = delayed_verify

        def read_first() -> None:
            try:
                results["first"] = reader.read(
                    object_key=first_key, generation=0, expected_length=len(first_data),
                    expected_sha256=hashlib.sha256(first_data).hexdigest(), media_type="audio/mpeg",
                    byte_range=ByteRange(0, 0),
                )
            except BaseException as error:
                errors.append(error)
            finally:
                first_finished.set()

        def read_second() -> None:
            try:
                results["second"] = reader.read(
                    object_key=second_key, generation=0, expected_length=len(second_data),
                    expected_sha256=hashlib.sha256(second_data).hexdigest(), media_type="audio/mpeg",
                    byte_range=ByteRange(0, 0),
                )
            except BaseException as error:
                errors.append(error)
            finally:
                second_finished.set()

        first_thread = threading.Thread(target=read_first)
        second_thread = threading.Thread(target=read_second)
        first_thread.start()
        first_entered_hash = first_hash_started.wait(timeout=1)
        second_thread.start()
        second_entered_hash = second_hash_started.wait(timeout=1)
        second_completed_before_release = second_finished.wait(timeout=1)
        release_first_hash.set()
        first_thread.join(timeout=2)
        second_thread.join(timeout=2)

        self.assertTrue(first_entered_hash)
        self.assertTrue(second_entered_hash)
        self.assertTrue(second_completed_before_release)
        self.assertTrue(first_finished.is_set())
        self.assertFalse(first_thread.is_alive())
        self.assertFalse(second_thread.is_alive())
        self.assertEqual(errors, [])
        self.assertEqual(results["first"].data, b"a")
        self.assertEqual(results["second"].data, b"b")
        self.assertEqual(reader.bytes_read, 2)
        self.assertEqual(reader.hash_bytes_read, len(first_data) + len(second_data))


if __name__ == "__main__":
    unittest.main(verbosity=2)
