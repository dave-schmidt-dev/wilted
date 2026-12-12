"""Ready audio remains retained until explicit retirement releases references."""

from __future__ import annotations

import unittest

from Server.retention import may_release_ready_media


class RetentionTests(unittest.TestCase):
    def test_ready_media_is_retained_indefinitely_without_explicit_retirement(self) -> None:
        self.assertFalse(may_release_ready_media(
            explicitly_retired=False, ready_reference_count=0, active_reference_count=0,
        ))

    def test_retirement_cannot_release_media_while_any_reference_remains(self) -> None:
        self.assertFalse(may_release_ready_media(
            explicitly_retired=True, ready_reference_count=1, active_reference_count=0,
        ))
        self.assertFalse(may_release_ready_media(
            explicitly_retired=True, ready_reference_count=0, active_reference_count=1,
        ))

    def test_explicitly_retired_unreferenced_media_can_be_released(self) -> None:
        self.assertTrue(may_release_ready_media(
            explicitly_retired=True, ready_reference_count=0, active_reference_count=0,
        ))

    def test_invalid_reference_counts_reject(self) -> None:
        with self.assertRaises(ValueError):
            may_release_ready_media(
                explicitly_retired=True, ready_reference_count=True, active_reference_count=0,
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
