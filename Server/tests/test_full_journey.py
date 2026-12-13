"""Ordering and denial checks for the Local-first journey control protocol."""

from __future__ import annotations

import copy
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace

from Server.authority import handle_request
from Server.authority_snapshot import make_snapshot
from Server.authority_store import SQLiteAuthorityStore
from Server.bridge_journey import sponsor_label
from Server.pilot_fixture import JourneyControlRejected, JourneyControls
from Server.tests.test_authority import fixture


class FullJourneyControlTests(unittest.TestCase):
    def test_fixture_labeler_cuts_both_reviewed_sponsor_variants(self) -> None:
        for variant in ("free sample", "free shipping"):
            words = ["science", "hour", "Blue", "Mountain", "Coffee", *variant.split(),
                     "now", "back", "to", "the", "show"]
            cues = [SimpleNamespace(id=number, text=word) for number, word in enumerate(words, 1)]
            response, detected = sponsor_label(cues)
            payload = json.loads(response)
            self.assertEqual(detected, variant)
            self.assertEqual(len(payload["breaks"]), 1)
            self.assertEqual(payload["breaks"][0]["startSegment"], 3)
            self.assertGreaterEqual(payload["breaks"][0]["endSegment"], 5 + len(variant.split()))
            self.assertEqual(payload["breaks"][0]["label"], "must-cut")

    def setUp(self) -> None:
        self.parent = tempfile.TemporaryDirectory(prefix="wilted-authority-test-full-journey-")
        self.addCleanup(self.parent.cleanup)
        root = Path(self.parent.name) / "wilted-authority-test-store"
        SQLiteAuthorityStore.create_synthetic_test_directory(root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(root)
        seed = fixture()
        local = copy.deepcopy(seed["emptyFeedSnapshot"]["scope"])
        records = copy.deepcopy(seed["emptyFeedSnapshot"]["records"])
        self.scope = local
        self.snapshot = make_snapshot(local, records)
        self.store.register_local_scope(local)
        self.prepare_count = 0
        self.return_check_count = 0
        self.fail_prepare = False
        self.fail_return_check = False
        self.controls = JourneyControls(
            self.store, local,
            prepare=self._prepare,
            verify_return=self._verify_return,
        )

    def _prepare(self) -> dict[str, object]:
        self.prepare_count += 1
        if self.fail_prepare:
            raise RuntimeError("synthetic prepare callback failure")
        return {"renderCount": 1}

    def _verify_return(self) -> dict[str, object]:
        self.return_check_count += 1
        if self.fail_return_check:
            raise RuntimeError("synthetic return callback failure")
        return {"local": True}

    def _activate(self) -> None:
        transfer_id = "full-journey-transfer"
        journal_id = "full-journey-journal"
        begin = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2,
            "transferID": transfer_id, "snapshot": self.snapshot,
        })
        self.assertTrue(begin["accepted"], begin)
        active = handle_request(self.store, {
            "protocolVersion": 1, "operation": "activateOptIn", "scope": self.scope,
            "journalID": journal_id, "journalGeneration": 2,
            "transferID": transfer_id, "snapshotDigest": self.snapshot["digest"],
            "snapshotCount": self.snapshot["recordCount"],
        })
        self.assertTrue(active["accepted"], active)

    def _return_to_local(self) -> None:
        active_scope = dict(self.scope, epoch=self.scope["epoch"] + 1)
        journal_id = "full-journey-journal"
        transfer_id = "full-journey-transfer"
        frozen = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginReturn", "scope": active_scope,
            "journalID": journal_id, "journalGeneration": 4, "transferID": transfer_id,
        })
        self.assertTrue(frozen["accepted"], frozen)
        returned = handle_request(self.store, {
            "protocolVersion": 1, "operation": "finishReturn", "scope": active_scope,
            "journalID": journal_id, "journalGeneration": 5, "transferID": transfer_id,
            "snapshot": frozen["snapshot"],
        })
        self.assertTrue(returned["accepted"], returned)

    def test_prepare_control_is_denied_before_real_activation(self) -> None:
        with self.assertRaisesRegex(JourneyControlRejected, "authority_phase_mismatch"):
            self.controls.apply({"control": "advance_and_prepare"})
        self.assertEqual(self.prepare_count, 0)

    def test_duplicate_prepare_control_is_denied_after_one_active_run(self) -> None:
        self._activate()
        first = self.controls.apply({"control": "advance_and_prepare"})
        self.assertTrue(first["accepted"])
        self.assertEqual(first["evidence"], {"renderCount": 1})
        with self.assertRaisesRegex(JourneyControlRejected, "duplicate_or_out_of_order_control"):
            self.controls.apply({"control": "advance_and_prepare"})
        self.assertEqual(self.prepare_count, 1)

    def test_failed_prepare_callback_is_final_and_cannot_replay(self) -> None:
        self._activate()
        self.fail_prepare = True
        with self.assertRaisesRegex(RuntimeError, "prepare callback failure"):
            self.controls.apply({"control": "advance_and_prepare"})
        self.assertEqual(self.controls.state, "failed")
        self.fail_prepare = False
        with self.assertRaisesRegex(JourneyControlRejected, "duplicate_or_out_of_order_control"):
            self.controls.apply({"control": "advance_and_prepare"})
        self.assertEqual(self.prepare_count, 1)

    def test_failed_return_callback_is_final_and_cannot_replay(self) -> None:
        self._activate()
        self.controls.apply({"control": "advance_and_prepare"})
        self._return_to_local()
        self.fail_return_check = True
        with self.assertRaisesRegex(RuntimeError, "return callback failure"):
            self.controls.apply({"control": "complete_after_return"})
        self.assertEqual(self.controls.state, "failed")
        self.fail_return_check = False
        with self.assertRaisesRegex(JourneyControlRejected, "duplicate_or_out_of_order_control"):
            self.controls.apply({"control": "complete_after_return"})
        self.assertEqual((self.prepare_count, self.return_check_count), (1, 1))

    def test_work_controls_are_denied_after_real_local_return(self) -> None:
        self._activate()
        self.controls.apply({"control": "advance_and_prepare"})
        self._return_to_local()
        completed = self.controls.apply({"control": "complete_after_return"})
        self.assertTrue(completed["evidence"]["local"])
        with self.assertRaisesRegex(JourneyControlRejected, "duplicate_or_out_of_order_control"):
            self.controls.apply({"control": "advance_and_prepare"})
        with self.assertRaisesRegex(JourneyControlRejected, "duplicate_or_out_of_order_control"):
            self.controls.apply({"control": "complete_after_return"})
        self.assertEqual((self.prepare_count, self.return_check_count), (1, 1))

    def test_unknown_and_extra_fields_are_denied_without_running_work(self) -> None:
        with self.assertRaisesRegex(JourneyControlRejected, "unknown_control"):
            self.controls.apply({"control": "activate_cloud"})
        with self.assertRaisesRegex(JourneyControlRejected, "invalid_control"):
            self.controls.apply({"control": "advance_and_prepare", "scope": self.scope})
        self.assertEqual((self.prepare_count, self.return_check_count), (0, 0))


if __name__ == "__main__":
    unittest.main(verbosity=2)
