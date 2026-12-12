"""Safe setup-frame parsing for the private Swift bridge."""

from __future__ import annotations

import base64
import io
import unittest

from Server.test_transport import _public_key, _read_line, _unique_pairs


class BridgeTransportParsingTests(unittest.TestCase):
    def test_public_key_requires_canonical_32_byte_base64url(self) -> None:
        value = base64.urlsafe_b64encode(bytes(range(32))).decode("ascii").rstrip("=")
        self.assertEqual(_public_key(value), bytes(range(32)))
        for invalid in (value + "=", value[:-1], "!" * 43):
            with self.subTest(invalid=invalid[:4]), self.assertRaises(ValueError):
                _public_key(invalid)

    def test_setup_frame_is_bounded_and_line_delimited(self) -> None:
        self.assertEqual(_read_line(io.BytesIO(b"{}\n")), b"{}")
        for invalid in (b"", b"{}", b"x" * 9 + b"\n"):
            with self.subTest(length=len(invalid)), self.assertRaises(ValueError):
                _read_line(io.BytesIO(invalid), maximum=8)

    def test_duplicate_frame_keys_are_rejected(self) -> None:
        with self.assertRaisesRegex(ValueError, "duplicate frame key"):
            _unique_pairs([("ready", True), ("ready", False)])


if __name__ == "__main__":
    unittest.main(verbosity=2)
