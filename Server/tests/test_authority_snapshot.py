"""Strict optional cloud-label consent fields in the authority wire snapshot."""

from __future__ import annotations

import copy
import unittest

from Server.authority_snapshot import SnapshotError, make_snapshot
from Server.tests.test_authority import fixture


def policy_snapshot(changes: dict) -> dict:
    base = fixture()["snapshot"]
    records = copy.deepcopy(base["records"])
    row = next(item for item in records if item["kind"] == "policy")
    row["policy"].update(changes)
    return make_snapshot(base["scope"], records)


class AuthoritySnapshotConsentTests(unittest.TestCase):
    def test_legacy_policy_round_trips_without_adding_consent_defaults(self) -> None:
        base = fixture()["snapshot"]
        self.assertEqual(make_snapshot(base["scope"], base["records"]), base)
        policy = next(row["policy"] for row in base["records"] if row["kind"] == "policy")
        self.assertFalse({"adFree", "removeSelfPromotion", "cloudLabellingApproved", "cloudLabelProvider"}
                         & policy.keys())

    def test_explicit_fixture_approval_and_house_promo_consent_are_valid(self) -> None:
        snapshot = policy_snapshot({
            "removeAds": True,
            "adFree": False,
            "removeSelfPromotion": True,
            "cloudLabellingApproved": True,
            "cloudLabelProvider": "fixture",
        })
        policy = next(row["policy"] for row in snapshot["records"] if row["kind"] == "policy")
        self.assertEqual(policy["cloudLabelProvider"], "fixture")
        self.assertTrue(policy["cloudLabellingApproved"])

    def test_optional_flags_reject_non_boolean_wire_values(self) -> None:
        for name in ("adFree", "removeSelfPromotion", "cloudLabellingApproved"):
            for value in (0, 1, "true", None):
                with self.subTest(name=name, value=value), self.assertRaises(SnapshotError):
                    policy_snapshot({name: value})

    def test_provider_is_an_optional_nonempty_fixture_string(self) -> None:
        for value in (None, "", "live", "Fixture", True, 1):
            with self.subTest(value=value), self.assertRaises(SnapshotError):
                policy_snapshot({"cloudLabelProvider": value})

    def test_contradictory_consent_combinations_are_rejected(self) -> None:
        cases = (
            {"removeAds": False, "removeSelfPromotion": True},
            {"removeAds": True, "adFree": True, "removeSelfPromotion": True},
            {"removeAds": False, "adFree": False, "cloudLabellingApproved": True,
             "cloudLabelProvider": "fixture"},
            {"removeAds": True, "cloudLabellingApproved": True, "cloudLabelProvider": "fixture"},
            {"removeAds": True, "adFree": True, "cloudLabellingApproved": True,
             "cloudLabelProvider": "fixture"},
            {"removeAds": True, "adFree": False, "cloudLabellingApproved": True},
            {"removeAds": True, "adFree": False, "cloudLabelProvider": "fixture"},
            {"removeAds": True, "adFree": False, "cloudLabellingApproved": False,
             "cloudLabelProvider": "fixture"},
            {"removeAds": True, "adFree": False, "cloudLabellingApproved": True,
             "cloudLabelProvider": "fixture", "providerReady": True},
            {"removeAds": True, "adFree": False, "cloudLabellingApproved": True,
             "cloudLabelProvider": "fixture", "credentialAvailable": True},
        )
        for changes in cases:
            with self.subTest(changes=changes), self.assertRaises(SnapshotError):
                policy_snapshot(changes)


if __name__ == "__main__":
    unittest.main()
