"""Lease-fenced checkpoint reservation and ambiguous delivery tests."""

from __future__ import annotations

import unittest
from datetime import timedelta
from pathlib import Path

from Server.authority import handle_request
from Server.authority_store import AuthorityRejected
from Server.checkpoints import CheckpointRejected, ExternalRequest, StageCheckpoints
from Server.cues import Cue
from Server.leases import LeaseRejected
from Server.label_policy import LabelPolicy, NotSentReason, resolve_signed_label_policy
from Server.timeline import build_timeline
from Server.providers import DeterministicFixtureProvider
from Server.render import LinuxPreparationRenderer
from Server.service_access import SERVICE_AUDIENCE
from Server.tests import test_lease


class StageCheckpointTests(unittest.TestCase):
    def setUp(self) -> None:
        self.harness = test_lease.LeaseTests()
        self.harness.setUp()
        self.addCleanup(self.harness.tearDown)
        self.feed = self.harness.feeds["one"]
        self.scope = self.feed["scope"]
        self.lease_manager = self.feed["manager"]
        self.capability = self.feed["capability"]
        self.lease = self.lease_manager.claim_next(self.scope, self.capability, request_id="checkpoint-job")
        self.assertIsNotNone(self.lease)
        self.assertTrue(self.lease_manager.begin_execution(self.lease, self.capability))
        self.checkpoints = StageCheckpoints(
            store=self.harness.store, lease_manager=self.lease_manager,
            service_access=self.feed["access"], lease=self.lease,
            capability=self.capability, clock=self.harness.clock,
        )
        self.request_digest = "a" * 64

    def test_external_start_is_single_holder_and_accepts_only_its_reply(self) -> None:
        holder = self.checkpoints.start_external("labels", "cue-set-1", request_digest=self.request_digest)
        self.assertIsInstance(holder, ExternalRequest)
        with self.assertRaisesRegex(CheckpointRejected, "ambiguous_stage"):
            self.checkpoints.start_external("labels", "cue-set-1", request_digest=self.request_digest)
        with self.assertRaisesRegex(CheckpointRejected, "holder_mismatch"):
            self.checkpoints.accept_external("labels", "cue-set-1", request_digest=self.request_digest,
                                             holder_token="wrong-holder", reply={"reply": "[]"})

        accepted = self.checkpoints.accept_external(
            "labels", "cue-set-1", request_digest=self.request_digest,
            holder_token=holder.holder_token, reply={"reply": "[]"},
        )
        self.assertEqual(accepted.state, "accepted")
        self.assertEqual(accepted.payload["reply"], {"reply": "[]"})
        replay = self.checkpoints.start_external("labels", "cue-set-1", request_digest=self.request_digest)
        self.assertEqual(replay, accepted)

    def test_acknowledged_return_between_reservation_and_send_blocks_provider(self) -> None:
        provider = DeterministicFixtureProvider(lambda _cues: "[]")
        reads = 0

        def trusted_policy(_policy: dict) -> LabelPolicy:
            nonlocal reads
            reads += 1
            if reads == 2:
                reply = handle_request(self.harness.store, {
                    "protocolVersion": 1, "operation": "beginReturn", "scope": self.scope,
                    "journalID": self.feed["journal"], "journalGeneration": 4,
                    "transferID": self.feed["transfer"],
                })
                self.assertTrue(reply["accepted"], reply)
            return LabelPolicy(True, False, False, True, True, True, False)

        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=trusted_policy, clock=self.harness.clock,
        )
        signed = {"removeAds": True, "adFree": False, "cloudLabellingApproved": True,
                  "cloudLabelProvider": "fixture"}
        initial, _enabled, decision = resolve_signed_label_policy(
            signed, trusted_policy(signed), provider_id="fixture")
        self.assertIsNone(decision)
        with self.assertRaises((LeaseRejected, AuthorityRejected)):
            renderer._load_or_label(
                show_title="Synthetic Show", policy=signed, cues=[], duration=10.0,
                checkpoints=self.checkpoints, request_digest=self.request_digest,
                label_key="return-during-policy-read", initial_policy=initial,
            )
        self.assertEqual(provider.request_count, 0)

    def test_trusted_label_switch_is_rechecked_after_external_reservation(self) -> None:
        signed = {
            "removeAds": True, "adFree": False, "cloudLabellingApproved": True,
            "cloudLabelProvider": "fixture",
        }
        trusted_reads = 0

        def trusted_policy(_policy: dict) -> LabelPolicy:
            nonlocal trusted_reads
            trusted_reads += 1
            return LabelPolicy(True, False, False, trusted_reads == 1, True, True, False)

        provider = DeterministicFixtureProvider(lambda _cues: "[]")
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=trusted_policy, clock=self.harness.clock,
        )
        initial, _enabled, decision = resolve_signed_label_policy(
            signed, trusted_policy(signed), provider_id="fixture")
        self.assertIsNone(decision)
        result = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[], duration=10.0,
            checkpoints=self.checkpoints, request_digest="b" * 64,
            label_key="switch-between-reserve-and-send", initial_policy=initial,
        )
        self.assertEqual(result[:2], (None, "switch-off"))
        self.assertEqual(provider.request_count, 0)
        recovered = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[], duration=10.0,
            checkpoints=self.checkpoints, request_digest="b" * 64,
            label_key="switch-between-reserve-and-send", initial_policy=initial,
        )
        self.assertEqual(recovered[:2], (None, "switch-off"))
        self.assertEqual(len(recovered), 3)
        self.assertEqual(provider.request_count, 0)

    def test_first_lookup_no_send_is_terminal_across_recovery(self) -> None:
        signed = {
            "removeAds": True, "adFree": False, "cloudLabellingApproved": True,
            "cloudLabelProvider": "fixture",
        }
        denied = LabelPolicy(True, False, False, False, True, True, False)
        initial, _enabled, decision = resolve_signed_label_policy(
            signed, denied, provider_id="fixture")
        provider = DeterministicFixtureProvider(lambda _cues: "[]")
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=lambda _policy: denied, clock=self.harness.clock,
        )
        first = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[], duration=10.0,
            checkpoints=self.checkpoints, request_digest="d" * 64,
            label_key="first-lookup-switch-off", initial_policy=initial,
            initial_decision=decision,
        )
        self.assertEqual(first[:2], (None, "switch-off"))
        saved = self.checkpoints.read("labels", "first-lookup-switch-off")
        self.assertEqual(saved.payload["reply"]["reason"], "switch-off")
        self.assertEqual(saved.state, "accepted")

        approved = LabelPolicy(True, False, False, True, True, True, False)
        recovered_policy, _enabled, recovered_decision = resolve_signed_label_policy(
            signed, approved, provider_id="fixture")
        recovered = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[], duration=10.0,
            checkpoints=self.checkpoints, request_digest="d" * 64,
            label_key="first-lookup-switch-off", initial_policy=recovered_policy,
            initial_decision=recovered_decision,
        )
        self.assertEqual(recovered[:2], (None, "switch-off"))
        self.assertEqual(len(recovered), 3)
        self.assertEqual(provider.request_count, 0)

    def test_withdrawn_house_promo_permission_is_intersected_before_cuts(self) -> None:
        signed = {
            "removeAds": True, "adFree": False, "removeSelfPromotion": True,
            "cloudLabellingApproved": True, "cloudLabelProvider": "fixture",
        }
        trusted_reads = 0

        def trusted_policy(_policy: dict) -> LabelPolicy:
            nonlocal trusted_reads
            trusted_reads += 1
            return LabelPolicy(True, trusted_reads == 1, False, True, True, True, False)

        provider = DeterministicFixtureProvider(lambda _cues:
            '{"breaks":[{"startSegment":0,"endSegment":0,"kind":"house-promo",'
            '"label":"must-cut","advertisers":[]}]}'
        )
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=trusted_policy, clock=self.harness.clock,
        )
        initial, _enabled, decision = resolve_signed_label_policy(
            signed, trusted_policy(signed), provider_id="fixture")
        self.assertIsNone(decision)
        parsed, reason, effective = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="c" * 64,
            label_key="house-promo-permission-change", initial_policy=initial,
        )
        self.assertIsNone(reason)
        self.assertFalse(effective.remove_self_promotion)
        timeline = build_timeline(parsed.breaks, 10.0, remove_ads=effective.remove_ads,
                                  remove_self_promotion=effective.remove_self_promotion)
        self.assertFalse(timeline.cuts)
        approved = LabelPolicy(True, True, False, True, True, True, False)
        recovered_renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=lambda _policy: approved, clock=self.harness.clock,
        )
        recovered_initial, _enabled, recovered_decision = resolve_signed_label_policy(
            signed, approved, provider_id="fixture")
        recovered, recovered_reason, recovered_effective = recovered_renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="c" * 64,
            label_key="house-promo-permission-change", initial_policy=recovered_initial,
            initial_decision=recovered_decision,
        )
        self.assertIsNone(recovered_reason)
        self.assertFalse(recovered_effective.remove_self_promotion)
        recovered_timeline = build_timeline(
            recovered.breaks, 10.0, remove_ads=recovered_effective.remove_ads,
            remove_self_promotion=recovered_effective.remove_self_promotion,
        )
        self.assertFalse(recovered_timeline.cuts)
        self.assertEqual(provider.request_count, 1)

    def test_replay_restrictions_survive_a_second_restart(self) -> None:
        signed = {
            "removeAds": True, "adFree": False, "removeSelfPromotion": True,
            "cloudLabellingApproved": True, "cloudLabelProvider": "fixture",
        }
        reply = '{"breaks":[{"startSegment":0,"endSegment":0,"kind":"house-promo",' \
                '"label":"must-cut","advertisers":[]}]}'
        provider = DeterministicFixtureProvider(lambda _cues: reply)
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=lambda _policy: LabelPolicy(True, True, False, True, True, True, False),
            clock=self.harness.clock,
        )
        approved = LabelPolicy(True, True, False, True, True, True, False)

        # First intent: a reply was accepted with house-promo permission.
        first_policy, _enabled, first_decision = resolve_signed_label_policy(
            signed, approved, provider_id="fixture")
        first = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="f" * 64,
            label_key="replay-switch-off", initial_policy=first_policy,
            initial_decision=first_decision,
        )
        self.assertTrue(first[0].breaks)

        # The next launch observes switch-off and renders no cut, then crashes.
        switch_off = LabelPolicy(True, True, False, False, True, True, False)
        switch_policy, _enabled, switch_decision = resolve_signed_label_policy(
            signed, switch_off, provider_id="fixture")
        narrowed = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="f" * 64,
            label_key="replay-switch-off", initial_policy=switch_policy,
            initial_decision=switch_decision,
        )
        self.assertEqual(narrowed[:2], (None, NotSentReason.SWITCH_OFF.value))

        restored = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="f" * 64,
            label_key="replay-switch-off", initial_policy=first_policy,
            initial_decision=first_decision,
        )
        self.assertEqual(restored[:2], (None, NotSentReason.SWITCH_OFF.value))
        self.assertEqual(provider.request_count, 1)

    def test_house_replay_restriction_survives_a_second_restart(self) -> None:
        signed = {
            "removeAds": True, "adFree": False, "removeSelfPromotion": True,
            "cloudLabellingApproved": True, "cloudLabelProvider": "fixture",
        }
        reply = '{"breaks":[{"startSegment":0,"endSegment":0,"kind":"house-promo",' \
                '"label":"must-cut","advertisers":[]}]}'
        provider = DeterministicFixtureProvider(lambda _cues: reply)
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=lambda _policy: LabelPolicy(True, True, False, True, True, True, False),
            clock=self.harness.clock,
        )
        approved = LabelPolicy(True, True, False, True, True, True, False)
        second_policy, _enabled, second_decision = resolve_signed_label_policy(
            signed, approved, provider_id="fixture")
        second = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="a" * 64,
            label_key="replay-house-restriction", initial_policy=second_policy,
            initial_decision=second_decision,
        )
        self.assertTrue(second[0].breaks)

        house_off = LabelPolicy(True, False, False, True, True, True, False)
        house_policy, _enabled, house_decision = resolve_signed_label_policy(
            signed, house_off, provider_id="fixture")
        house_narrowed = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="a" * 64,
            label_key="replay-house-restriction", initial_policy=house_policy,
            initial_decision=house_decision,
        )
        self.assertIsNone(house_narrowed[1])
        self.assertFalse(house_narrowed[2].remove_self_promotion)

        house_restored = renderer._load_or_label(
            show_title="Synthetic Show", policy=signed, cues=[Cue(0, 1.0, 2.0, "Our membership")],
            duration=10.0, checkpoints=self.checkpoints, request_digest="a" * 64,
            label_key="replay-house-restriction", initial_policy=second_policy,
            initial_decision=second_decision,
        )
        self.assertFalse(house_restored[2].remove_self_promotion)
        house_timeline = build_timeline(
            house_restored[0].breaks, 10.0, remove_ads=house_restored[2].remove_ads,
            remove_self_promotion=house_restored[2].remove_self_promotion,
        )
        self.assertFalse(house_timeline.cuts)
        self.assertEqual(provider.request_count, 1)

    def test_accepted_invalid_reply_under_daily_cap_is_not_retried(self) -> None:
        signed = {
            "removeAds": True, "adFree": False, "cloudLabellingApproved": True,
            "cloudLabelProvider": "fixture",
        }
        approved = LabelPolicy(True, False, False, True, True, True, False)
        provider = DeterministicFixtureProvider(lambda _cues: "not-json")
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=lambda _policy: approved, clock=self.harness.clock,
        )
        initial, _enabled, decision = resolve_signed_label_policy(
            signed, approved, provider_id="fixture")
        with self.assertRaisesRegex(ValueError, "unusable_answer"):
            renderer._load_or_label(
                show_title="Synthetic Show", policy=signed, cues=[], duration=10.0,
                checkpoints=self.checkpoints, request_digest="e" * 64,
                label_key="accepted-invalid-under-cap", initial_policy=initial,
                initial_decision=decision,
            )
        capped = LabelPolicy(True, False, False, True, True, True, True)
        capped_initial, _enabled, capped_decision = resolve_signed_label_policy(
            signed, capped, provider_id="fixture")
        recovered_renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            label_policy_for=lambda _policy: capped, clock=self.harness.clock,
        )
        with self.assertRaisesRegex(ValueError, "unusable_answer"):
            recovered_renderer._load_or_label(
                show_title="Synthetic Show", policy=signed, cues=[], duration=10.0,
                checkpoints=self.checkpoints, request_digest="e" * 64,
                label_key="accepted-invalid-under-cap", initial_policy=capped_initial,
                initial_decision=capped_decision,
            )
        self.assertEqual(provider.request_count, 1)

    def test_unknown_send_cannot_be_restarted_or_replaced_by_deferred(self) -> None:
        holder = self.checkpoints.start_external("labels", "cue-set-2", request_digest=self.request_digest)
        self.checkpoints.mark_unknown("labels", "cue-set-2", request_digest=self.request_digest,
                                      holder_token=holder.holder_token)
        with self.assertRaisesRegex(CheckpointRejected, "ambiguous_stage"):
            self.checkpoints.start_external("labels", "cue-set-2", request_digest=self.request_digest)
        with self.assertRaisesRegex(CheckpointRejected, "ambiguous_stage"):
            self.checkpoints.write("labels", "cue-set-2", {"retry": True}, state="deferred")

    def test_no_send_checkpoint_and_queue_deadline_commit_together(self) -> None:
        holder = self.checkpoints.start_external("labels", "cue-set-3", request_digest=self.request_digest)
        until = self.harness.clock() + timedelta(seconds=280)
        deferred = self.checkpoints.defer_external(
            "labels", "cue-set-3", request_digest=self.request_digest,
            holder_token=holder.holder_token, until=until, reason="provider-rate-limited",
        )
        self.assertEqual(deferred.state, "deferred")
        self.assertEqual(deferred.payload["deferral"]["waitUntilMilliseconds"],
                         int(until.timestamp() * 1000))
        lease_row = self.harness.store.with_active_scope_transaction(
            self.scope, lambda connection, _scope, _snapshot: connection.execute(
                "SELECT status,active_ms FROM feed_leases WHERE token=?", (self.lease.token,)
            ).fetchone(),
        )
        self.assertEqual(lease_row["status"], "deferred")

        # Simulate process death after the atomic checkpoint commit, then recover early.
        self.harness.clock.value += timedelta(seconds=121)
        self.assertIsNone(self.lease_manager.claim_next(
            self.scope, self.capability, request_id="checkpoint-job"))
        self.harness.clock.value = until + timedelta(seconds=1)
        resumed = self.lease_manager.claim_next(
            self.scope, self.capability, request_id="checkpoint-job")
        self.assertIsNotNone(resumed)
        self.assertEqual(resumed.attempt, self.lease.attempt)
        self.assertTrue(self.lease_manager.begin_execution(resumed, self.capability))
        self.lease_manager.finish(resumed, self.capability, outcome="complete")

    def test_label_stage_identity_spans_keys_and_reuses_only_matching_accepted_proof(self) -> None:
        first_digest = "a" * 64
        second_digest = "b" * 64
        holder = self.checkpoints.start_external("labels", "old-key", request_digest=first_digest)
        self.assertTrue(self.checkpoints.has_ambiguous_label_delivery())
        with self.assertRaisesRegex(CheckpointRejected, "ambiguous_stage"):
            self.checkpoints.start_external("labels", "new-key", request_digest=first_digest)
        self.checkpoints.accept_external(
            "labels", "old-key", request_digest=first_digest,
            holder_token=holder.holder_token, reply={"status": "replied", "response": {"safe": True}},
        )
        self.assertFalse(self.checkpoints.has_ambiguous_label_delivery())
        found = self.checkpoints.find_label_checkpoint("new-key", request_digest=first_digest)
        self.assertEqual(found.state, "accepted")
        reused = self.checkpoints.start_external("labels", "new-key", request_digest=first_digest)
        self.assertEqual(reused.state, "accepted")
        with self.assertRaisesRegex(CheckpointRejected, "identity_drift"):
            self.checkpoints.find_label_checkpoint("new-key", request_digest=second_digest)
        with self.assertRaisesRegex(CheckpointRejected, "identity_drift"):
            self.checkpoints.start_external("labels", "new-key", request_digest=second_digest)

    def test_late_resumption_after_wait_limit_keeps_original_without_sending_again(self) -> None:
        request_digest = "c" * 64
        holder = self.checkpoints.start_external("labels", "cue-set-late", request_digest=request_digest)
        first = self.harness.clock()
        until = first + timedelta(minutes=2)
        self.checkpoints.defer_external(
            "labels", "cue-set-late", request_digest=request_digest,
            holder_token=holder.holder_token, until=until, reason="provider-unavailable",
        )

        self.harness.clock.value = first + timedelta(seconds=9000)
        token = self.feed["issuer"].issue(
            subject=self.feed["worker"].subject, project_id=self.feed["worker"].project_id,
            principal=self.feed["worker"].principal, audience=SERVICE_AUDIENCE,
            expires_at=int(self.harness.clock().timestamp()) + 1800,
        )
        capability = self.feed["access"].authorize_worker(token)
        resumed = self.lease_manager.claim_next(
            self.scope, capability, request_id="checkpoint-job")
        self.assertIsNotNone(resumed)
        self.assertTrue(self.lease_manager.begin_execution(resumed, capability))
        checkpoints = StageCheckpoints(
            store=self.harness.store, lease_manager=self.lease_manager,
            service_access=self.feed["access"], lease=resumed,
            capability=capability, clock=self.harness.clock,
        )
        deferred = checkpoints.read("labels", "cue-set-late")
        self.assertEqual(deferred.state, "deferred")
        provider = DeterministicFixtureProvider(lambda _cues: "[]")
        renderer = LinuxPreparationRenderer(
            model_dir=Path("unused"), speech_engine=object(), provider=provider,
            clock=self.harness.clock,
        )
        result = renderer._load_or_label(
            show_title="Synthetic Show", policy={
                "deferralCount": 1, "firstDeferredAtMilliseconds": int(first.timestamp() * 1000),
            }, cues=[], duration=10.0, checkpoints=checkpoints,
            request_digest=request_digest, label_key="cue-set-late",
            initial_policy=LabelPolicy(False, False),
        )
        self.assertEqual(result[:2], (None, "wait-limit"))
        self.assertEqual(provider.request_count, 0)
        self.assertEqual(checkpoints.read("labels", "cue-set-late").state, "accepted")


if __name__ == "__main__":
    unittest.main(verbosity=2)
