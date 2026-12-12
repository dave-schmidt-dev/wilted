"""Offline consent decisions and the real beginOptIn authority boundary."""

from __future__ import annotations

import copy
import tempfile
import unittest
from pathlib import Path

from Server.authority import handle_request
from Server.authority_snapshot import digest, make_snapshot
from Server.authority_store import SQLiteAuthorityStore
from Server.label_policy import LabelPolicy, NotSentReason, resolve_signed_label_policy
from Server.providers import DisabledLabelProvider
from Server.render import LinuxPreparationRenderer, PreparationParked
from Server.tests.test_authority import fixture


def _records_with_policy(changes: dict) -> list[dict]:
    records = copy.deepcopy(fixture()["snapshot"]["records"])
    policy = next(row["policy"] for row in records if row["kind"] == "policy")
    policy.update(changes)
    return records


def _unchecked_snapshot(changes: dict) -> dict:
    base = fixture()["snapshot"]
    records = _records_with_policy(changes)
    body = {
        "schemaVersion": base["schemaVersion"], "scope": base["scope"], "complete": True,
        "records": records, "recordCount": len(records),
    }
    return dict(body, digest=digest(body))


class LabelConsentAuthorityTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="wilted-consent-parent-")
        self.root = Path(self.temporary.name) / "wilted-authority-test-consent"
        SQLiteAuthorityStore.create_synthetic_test_directory(self.root)
        self.store = SQLiteAuthorityStore.for_synthetic_test_directory(self.root)
        self.scope = fixture()["snapshot"]["scope"]
        self.store.register_local_scope(self.scope)

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def _begin(self, snapshot: dict) -> dict:
        return handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginOptIn", "scope": self.scope,
            "journalID": "00000000-0000-4000-8000-000000000001",
            "journalGeneration": 2, "transferID": "consent-transfer", "snapshot": snapshot,
        })

    def test_legacy_remove_ads_without_cloud_consent_is_still_transferable(self) -> None:
        snapshot = make_snapshot(self.scope, _records_with_policy({"removeAds": True}))
        reply = self._begin(snapshot)
        self.assertTrue(reply["accepted"])
        self.assertEqual(reply["state"]["snapshotDigest"], snapshot["digest"])

    def test_approved_fixture_policy_survives_opt_in_and_return_snapshot(self) -> None:
        snapshot = make_snapshot(self.scope, _records_with_policy({
            "removeAds": True, "adFree": False, "removeSelfPromotion": True,
            "cloudLabellingApproved": True, "cloudLabelProvider": "fixture",
        }))
        begun = self._begin(snapshot)
        self.assertTrue(begun["accepted"])
        active = handle_request(self.store, {
            "protocolVersion": 1, "operation": "activateOptIn", "scope": self.scope,
            "journalID": "00000000-0000-4000-8000-000000000001",
            "journalGeneration": 2, "transferID": "consent-transfer",
            "snapshotDigest": snapshot["digest"], "snapshotCount": snapshot["recordCount"],
        })
        self.assertTrue(active["accepted"])
        returned = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginReturn", "scope": active["state"]["scope"],
            "journalID": "00000000-0000-4000-8000-000000000001",
            "journalGeneration": 4, "transferID": "consent-transfer",
        })
        self.assertTrue(returned["accepted"])
        policy = next(row["policy"] for row in returned["snapshot"]["records"]
                      if row["kind"] == "policy")
        self.assertEqual(policy["cloudLabelProvider"], "fixture")
        self.assertTrue(policy["cloudLabellingApproved"])
        self.assertTrue(policy["removeSelfPromotion"])

    def test_signed_contradictions_are_denied_before_authority_freezes(self) -> None:
        cases = (
            {"removeAds": False, "removeSelfPromotion": True},
            {"removeAds": True, "adFree": True, "removeSelfPromotion": True},
            {"removeAds": True, "cloudLabellingApproved": True,
             "cloudLabelProvider": "fixture"},
            {"removeAds": True, "adFree": False, "cloudLabelProvider": "fixture"},
            {"removeAds": True, "adFree": False, "cloudLabellingApproved": True},
            {"removeAds": True, "adFree": False, "cloudLabellingApproved": True,
             "cloudLabelProvider": "fixture", "providerReady": True},
        )
        for changes in cases:
            reply = self._begin(_unchecked_snapshot(changes))
            with self.subTest(changes=changes):
                self.assertFalse(reply["accepted"])
                self.assertEqual(reply["errorCode"], "invalid_snapshot")
                self.assertEqual(reply["state"]["phase"], "local")


class SignedLabelDecisionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.ready = LabelPolicy(True, True, False, True, True, True, False)

    def test_complete_signed_and_server_approval_allows_only_fixture_send(self) -> None:
        signed = {"removeAds": True, "adFree": False, "removeSelfPromotion": True,
                  "cloudLabellingApproved": True, "cloudLabelProvider": "fixture"}
        effective, enabled, decision = resolve_signed_label_policy(
            signed, self.ready, provider_id="fixture")
        self.assertTrue(enabled)
        self.assertIsNone(decision)
        self.assertTrue(effective.remove_self_promotion)
        self.assertEqual(resolve_signed_label_policy(
            signed, self.ready, provider_id="disabled")[2], NotSentReason.PROVIDER_DISABLED)

    def test_legacy_consent_skips_without_sending(self) -> None:
        signed = {"removeAds": True}
        effective, enabled, decision = resolve_signed_label_policy(
            signed, self.ready, provider_id="fixture")
        self.assertFalse(enabled)
        self.assertFalse(effective.approved_feed)
        self.assertEqual(decision, NotSentReason.NOT_CONFIRMED)

    def test_trusted_gates_and_kill_switch_precede_approval(self) -> None:
        signed = {"removeAds": True, "adFree": False, "removeSelfPromotion": True,
                  "cloudLabellingApproved": True, "cloudLabelProvider": "fixture"}
        gates = (
            (LabelPolicy(False, True, False, True, True, True, False), NotSentReason.AD_REMOVAL_OFF),
            (LabelPolicy(True, True, False, False, True, True, False), NotSentReason.SWITCH_OFF),
            (LabelPolicy(True, True, False, True, False, True, False), NotSentReason.NO_KEY),
            (LabelPolicy(True, True, False, True, True, False, False), NotSentReason.NOT_CONFIRMED),
            (LabelPolicy(True, True, False, True, True, True, True), NotSentReason.DAILY_CAP),
        )
        for trusted, expected in gates:
            effective, enabled, decision = resolve_signed_label_policy(
                signed, trusted, provider_id="fixture")
            with self.subTest(expected=expected):
                self.assertEqual(decision, expected)
                if not trusted.remove_self_promotion:
                    self.assertFalse(effective.remove_self_promotion)

    def test_house_promo_cut_requires_both_signed_and_trusted_settings(self) -> None:
        signed = {"removeAds": True, "adFree": False, "removeSelfPromotion": True,
                  "cloudLabellingApproved": True, "cloudLabelProvider": "fixture"}
        for signed_setting, trusted_setting, expected in (
            (True, True, True), (True, False, False), (False, True, False),
        ):
            signed["removeSelfPromotion"] = signed_setting
            trusted = LabelPolicy(True, trusted_setting, False, True, True, True, False)
            effective, _, _ = resolve_signed_label_policy(signed, trusted, provider_id="fixture")
            self.assertEqual(effective.remove_self_promotion, expected)

    def test_ambiguous_resume_is_held_before_speech_even_when_labels_are_disabled(self) -> None:
        class SpeechMustNotRun:
            calls = 0

            def transcribe(self, *_args, **_kwargs):
                self.calls += 1
                raise AssertionError("ambiguous work reached speech")

        class AmbiguousCheckpoint:
            def has_ambiguous_label_delivery(self) -> bool:
                return True

        speech = SpeechMustNotRun()
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=speech, provider=DisabledLabelProvider(),
        )
        with self.assertRaisesRegex(PreparationParked, "ambiguous-label-delivery"):
            renderer.render(
                original=Path("unused"), source_media_type="audio/mpeg", source_version=None,
                source_etag=None, episode_id="episode-fixture", policy={"removeAds": False},
                lease_token="synthetic-lease", checkpoints=AmbiguousCheckpoint(),
                progress=lambda **_kwargs: None,
            )
        self.assertEqual(speech.calls, 0)


if __name__ == "__main__":
    unittest.main()
