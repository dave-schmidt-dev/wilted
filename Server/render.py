"""Offline Linux speech, deterministic label handoff, timeline and MP3 renderer."""

from __future__ import annotations

import hashlib
import json
import math
import tempfile
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Callable

from Server import ffmpeg
from Server.audio import MAX_AUDIO_SECONDS
from Server.chapters import read_embedded_id3_chapters, remap_chapters
from Server.checkpoints import Checkpoint, CheckpointRejected, ExternalRequest, StageCheckpoints
from Server.cues import Cue, TimedToken, build_cues, cue_digest
from Server.label_policy import (MAX_DEFERRED_DELAYS, LabelPolicy, NotSentReason,
                                 RetryResult, resolve_signed_label_policy, retry_decision)
from Server.label_prompt import PROMPT_VERSION, build_prompt
from Server.labels import (AcceptedBreak, LabelReplyRejected, ParsedLabels, RejectedBreak,
                           validate_response)
from Server.manifest import canonical_manifest
from Server.outcomes import PreparationOutcome
from Server.providers import (DeterministicFixtureProvider, DisabledLabelProvider,
                              LabelProvider, ProviderReply)
from Server.runtime import provenance
from Server.speech import SAMPLE_RATE, OfflineSpeechEngine, SpeechTranscript
from Server.identity import derive_podcast_revision
from Server.storage import ObjectVersion, ProgressReporter, RenderedAsset
from Server.timeline import KeepInterval, Timeline, build_timeline, remap_timed_rows, serialize_keep_map


LabelPolicyFactory = Callable[[dict], LabelPolicy]


class PreparationParked(ValueError):
    """Ambiguous external delivery requires a durable review hold."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


class PreparationDeferred(ValueError):
    """A definitely-not-sent request is waiting until a durable deadline."""

    def __init__(self, until: datetime, reason: str, *, committed: bool = False) -> None:
        super().__init__(reason)
        self.until = until
        self.reason = reason
        self.committed = committed


class LinuxPreparationRenderer:
    """Single-model, CPU-only pipeline with no live label transport."""

    def __init__(self, *, model_dir: Path,
                 provider: LabelProvider | None = None,
                 speech_engine: OfflineSpeechEngine | None = None,
                 label_policy_for: LabelPolicyFactory | None = None,
                 clock: Callable[[], datetime] | None = None) -> None:
        self._speech = speech_engine or OfflineSpeechEngine(model_dir)
        self._provider = provider or DisabledLabelProvider()
        if type(self._provider) not in {DisabledLabelProvider, DeterministicFixtureProvider}:
            raise ValueError("live_label_provider_not_available")
        self._label_policy_for = label_policy_for or _default_label_policy
        self._clock = clock or (lambda: datetime.now(timezone.utc))

    @property
    def label_provider_id(self) -> str:
        """Expose the fixed adapter identity for pre-media authority checks."""
        return self._provider.provider_id

    def render(self, *, original: Path, source_media_type: str,
               source_version: ObjectVersion, source_etag: str | None,
               episode_id: str, policy: dict, lease_token: str,
               checkpoints: StageCheckpoints,
               progress: ProgressReporter) -> RenderedAsset:
        """Render one immutable input and return its fully bound manifest."""
        if not isinstance(lease_token, str) or not lease_token:
            raise ValueError("invalid_worker_lease")
        if checkpoints.has_ambiguous_label_delivery():
            raise PreparationParked("ambiguous-label-delivery")
        source = {"sha256": "sha256:" + source_version.content_sha256,
                  "byteCount": source_version.byte_count, "etag": source_etag}
        transcript = self._speech_checkpoint(
            original=original, media_type=source_media_type, source_hash=source["sha256"],
            checkpoints=checkpoints, progress=progress,
        )
        requested_policy = self._label_policy_for(policy)
        label_policy, provider_enabled, decision = resolve_signed_label_policy(
            policy, requested_policy, provider_id=self._provider.provider_id,
        )
        show_title = str(policy.get("showTitle") or "Podcast").strip() or "Podcast"
        request_digest, label_key = _label_request(show_title, policy, list(transcript.cues))
        try:
            prior_label = checkpoints.find_label_checkpoint(label_key, request_digest=request_digest)
        except CheckpointRejected as error:
            if "ambiguous" in str(error):
                raise PreparationParked("ambiguous-label-delivery") from error
            if "identity_drift" in str(error):
                raise PreparationParked("label-checkpoint-drift-requires-review") from error
            raise
        parsed: ParsedLabels | None = None
        uncertain: str | None = None
        decision_reason: str | None = None
        try:
            if decision is NotSentReason.DAILY_CAP and prior_label is not None and prior_label.state in {
                "started", "unknown"
            }:
                raise PreparationParked("ambiguous-label-delivery")
            if decision is NotSentReason.DAILY_CAP and (prior_label is None or prior_label.state == "deferred"):
                retry = _retry(
                    failure="daily-cap", policy=policy, clock=self._clock,
                    retry_after_seconds=None,
                )
                if retry.wait_until is not None:
                    checkpoints.defer_without_external(
                        "labels", label_key, request_digest=request_digest,
                        until=retry.wait_until, reason=retry.reason,
                    )
                    raise PreparationDeferred(retry.wait_until, retry.reason, committed=True)
                decision_reason = retry.reason
                _record_label_decision(
                    checkpoints, label_key, request_digest, retry.reason, label_policy,
                )
            else:
                parsed, terminal_reason, label_policy = self._load_or_label(
                    show_title=show_title,
                    policy=policy, cues=list(transcript.cues),
                    duration=transcript.duration, checkpoints=checkpoints,
                    request_digest=request_digest, label_key=label_key,
                    initial_policy=label_policy, initial_decision=decision,
                )
                decision_reason = terminal_reason
        except LabelReplyRejected as error:
            uncertain = _safe_label_error(str(error))
        except CheckpointRejected as error:
            if "identity_drift" in str(error):
                raise PreparationParked("label-checkpoint-drift-requires-review") from error
            uncertain = ("ambiguous-label-delivery" if "ambiguous" in str(error)
                         or "holder" in str(error) else "unusable-answer")

        if decision_reason is not None:
            timeline = _whole_timeline(transcript.duration, "disabled", decision_reason)
        else:
            if uncertain == "ambiguous-label-delivery":
                review_key = hashlib.sha256((policy["policyVersion"] + "\n" + cue_digest(
                    list(transcript.cues))).encode("utf-8")).hexdigest()
                checkpoints.write("manifest", review_key, {"reason": uncertain}, state="accepted")
                raise PreparationParked(uncertain)
            timeline = build_timeline(
                parsed.breaks if parsed is not None else (), transcript.duration,
                remove_ads=label_policy.remove_ads,
                remove_self_promotion=label_policy.remove_self_promotion,
                uncertainty=uncertain,
            )
        cue_rows = [{"startSeconds": cue.start, "endSeconds": cue.end, "text": cue.text}
                    for cue in transcript.cues]
        remapped_transcript = remap_timed_rows(cue_rows, timeline.keeps)
        source_chapters = read_embedded_id3_chapters(original) or []
        label_rows, rejected_rows = _outcome_rows(parsed, timeline)
        outcome = PreparationOutcome(
            timeline.outcome, timeline.reason,
            len(label_rows) + len(rejected_rows), len(label_rows), tuple(rejected_rows),
            tuple(label_rows), sum(row["disposition"] == "cut" for row in label_rows),
            not timeline.cuts, (),
        ).as_dict()
        keeps = serialize_keep_map(timeline.keeps)
        chapters = remap_chapters(source_chapters, keeps)
        keep_pairs = tuple((row["startSeconds"], row["endSeconds"]) for row in keeps)

        destination = Path(tempfile.gettempdir()) / f"wilted-render-{uuid.uuid4().hex}.mp3"
        existed_before = destination.exists()
        last_output_progress = [0]

        def report_output_bytes(count: int, total: int, *, force: bool = False) -> None:
            """Report written bytes; encoder total is a cap, not a size estimate."""
            if force or count - last_output_progress[0] >= 4 * 1024 * 1024 or count == total:
                last_output_progress[0] = count
                progress(completed=count, total=total, message="prepared-bytes")

        try:
            if timeline.cuts or source_media_type.lower().split(";", 1)[0].strip() != "audio/mpeg":
                audio_hash, audio_bytes = ffmpeg.transcode_mp3(
                    original, media_type=source_media_type, destination=destination,
                    keep_intervals=keep_pairs,
                    progress=lambda count: report_output_bytes(count, ffmpeg.MAX_OUTPUT_BYTES),
                )
                report_output_bytes(audio_bytes, ffmpeg.MAX_OUTPUT_BYTES, force=True)
            else:
                audio_hash, audio_bytes = ffmpeg.copy_audio(
                    original, destination,
                    progress=lambda count: report_output_bytes(count, source_version.byte_count),
                )
                report_output_bytes(audio_bytes, source_version.byte_count, force=True)
            rendered_duration = ffmpeg.decode_duration(destination, media_type="audio/mpeg")
            if abs(rendered_duration - timeline.rendered_duration) > 0.2:
                raise ValueError("rendered_duration_mismatch")
            audio = {"sha256": audio_hash, "byteCount": audio_bytes,
                     "mediaType": "audio/mpeg", "durationSeconds": rendered_duration}
            runtime = _runtime_provenance(self._speech, policy)
            manifest = {
                "manifestVersion": 1,
                "episodeID": episode_id,
            "revisionID": derive_podcast_revision(episode_id, "sha256:" + audio_hash),
                "policyVersion": policy["policyVersion"],
                "testFixture": False,
                "source": source,
                "audio": audio,
                "durationSeconds": transcript.duration,
                "transcript": remapped_transcript,
                "chapters": chapters,
                "timeline": _timeline_dict(timeline, keeps),
                "outcome": outcome,
                "provenance": {
                    **runtime,
                    "policyVersion": policy["policyVersion"],
                    "labelProvider": self._provider.provider_id,
                    "labelModel": self._provider.model_id,
                },
            }
            manifest_sha256 = hashlib.sha256(canonical_manifest(manifest)).hexdigest()
            return RenderedAsset(destination, audio_hash, audio_bytes, "wilted-linux-parakeet-v1",
                                 policy["policyVersion"], manifest=manifest,
                                 manifest_sha256=manifest_sha256,
                                 duration_seconds=rendered_duration, temporary_output=True)
        except BaseException:
            if not existed_before:
                destination.unlink(missing_ok=True)
            raise

    def _speech_checkpoint(self, *, original: Path, media_type: str, source_hash: str,
                           checkpoints: StageCheckpoints,
                           progress: ProgressReporter) -> SpeechTranscript:
        model_hashes = dict(self._speech.model_hashes)
        request = {"sourceHash": source_hash, "modelSHA256": model_hashes,
                   "engineVersion": "wilted-linux-parakeet-v1"}
        key = hashlib.sha256(json.dumps(request, sort_keys=True, separators=(",", ":"),
                                       ensure_ascii=False).encode("utf-8")).hexdigest()
        saved = checkpoints.read("speech", key)
        if saved is not None and saved.state == "accepted":
            return _speech_from_checkpoint(saved.payload, model_hashes, source_hash)
        # This total is the 12-hour safety bound, not an estimated show length.
        total_samples = MAX_AUDIO_SECONDS * SAMPLE_RATE
        last_reported_samples = [0]

        def report_speech_progress(completed: int, _total: int, _stage: str) -> None:
            bounded = min(max(completed, 0), total_samples)
            if bounded > last_reported_samples[0]:
                last_reported_samples[0] = bounded
                progress(completed=bounded, total=total_samples, message="transcribed-samples")

        measured = self._speech.transcribe(
            original, media_type=media_type,
            progress=report_speech_progress,
        )
        payload = {
            "sourceHash": source_hash, "modelSHA256": model_hashes,
            "durationSeconds": measured.duration,
            "tokens": [{"text": item.text, "startSeconds": item.start, "endSeconds": item.end}
                       for item in measured.tokens],
        }
        checkpoints.write("speech", key, payload, state="accepted")
        return measured

    def _load_or_label(self, *, show_title: str, policy: dict,
                       cues: list[Cue], duration: float,
                       checkpoints: StageCheckpoints, request_digest: str,
                       label_key: str, initial_policy: LabelPolicy,
                       initial_decision: NotSentReason | None = None,
                       ) -> tuple[ParsedLabels | None, str | None, LabelPolicy]:
        prior = checkpoints.read("labels", label_key)
        if prior is not None and prior.state == "deferred":
            deferral = prior.payload.get("deferral")
            if isinstance(deferral, dict):
                wait_ms = deferral.get("waitUntilMilliseconds")
                reason = deferral.get("reason")
                if type(wait_ms) is not int or type(reason) is not str:
                    raise PreparationParked("label-checkpoint-drift-requires-review")
                until = _datetime_from_milliseconds(wait_ms)
                if self._clock().astimezone(timezone.utc) < until:
                    raise PreparationDeferred(until, reason)
                first_ms = policy.get("firstDeferredAtMilliseconds")
                if first_ms is None:
                    first_ms = deferral.get("firstDeferredAtMilliseconds")
                if type(first_ms) is not int:
                    raise PreparationParked("label-checkpoint-drift-requires-review")
                first = _datetime_from_milliseconds(first_ms)
                try:
                    deadline = first + timedelta(seconds=7200)
                except OverflowError:
                    deadline = datetime.max.replace(tzinfo=timezone.utc)
                if self._clock().astimezone(timezone.utc) > deadline:
                    checkpoints.write("labels", label_key, {
                        "requestDigest": request_digest,
                        "reply": _not_sent_reply("wait-limit", initial_policy),
                    }, state="accepted")
                    return None, "wait-limit", initial_policy
            else:
                raise PreparationParked("label-checkpoint-drift-requires-review")
        if (prior is None or prior.state == "deferred") and initial_decision is not None \
                and initial_decision is not NotSentReason.DAILY_CAP:
            _record_label_decision(
                checkpoints, label_key, request_digest, initial_decision.value, initial_policy,
            )
            return None, initial_decision.value, initial_policy
        started = checkpoints.start_external("labels", label_key, request_digest=request_digest)
        effective_policy = initial_policy
        restriction_reason: str | None = None
        if isinstance(started, Checkpoint):
            stored = started.payload.get("reply")
            if not isinstance(stored, dict):
                raise LabelReplyRejected("unusable_answer")
            stored_policy = _stored_label_policy(stored, initial_policy)
            effective_policy = _intersect_label_policy(
                initial_policy, stored_policy,
            )
            if stored.get("status") == "not_sent" and isinstance(stored.get("reason"), str):
                return None, _safe_label_error(stored["reason"]), effective_policy
            if stored.get("status") != "replied":
                raise LabelReplyRejected("unusable_answer")
            _record_replay_restrictions(
                checkpoints, label_key, request_digest, stored_policy, effective_policy,
                initial_decision,
            )
            effective_policy, restriction_reason = _apply_replay_restrictions(
                checkpoints, label_key, request_digest, effective_policy,
            )
            response = stored.get("response")
        else:
            _current_effective, _current_provider_enabled, current_decision = resolve_signed_label_policy(
                policy, self._label_policy_for(policy), provider_id=self._provider.provider_id,
            )
            effective_policy = _intersect_label_policy(initial_policy, _current_effective)
            if current_decision is not None:
                if current_decision is NotSentReason.DAILY_CAP:
                    retry = _retry(failure="daily-cap", policy=policy, clock=self._clock,
                                   retry_after_seconds=None)
                    if retry.wait_until is not None:
                        checkpoints.defer_external(
                            "labels", label_key, request_digest=request_digest,
                            holder_token=started.holder_token, until=retry.wait_until,
                            reason=retry.reason,
                        )
                        raise PreparationDeferred(retry.wait_until, retry.reason, committed=True)
                    current_decision = NotSentReason.DAILY_CAP
                _accept_reply(checkpoints, label_key, request_digest, started,
                              ProviderReply("not_sent", None, current_decision.value), effective_policy)
                return None, current_decision.value, effective_policy
            checkpoints.require_external_send(
                "labels", label_key, request_digest=request_digest,
                holder_token=started.holder_token,
            )
            try:
                reply = self._provider.label(show_title=show_title, cues=cues)
            except Exception:
                checkpoints.mark_unknown("labels", label_key, request_digest=request_digest,
                                         holder_token=started.holder_token)
                raise LabelReplyRejected("ambiguous-label-delivery") from None
            if reply.status == "not_sent":
                retry = _retry(failure=reply.reason or "temporary", policy=policy,
                               clock=self._clock, retry_after_seconds=reply.retry_after_seconds)
                if retry.wait_until is not None:
                    checkpoints.defer_external(
                        "labels", label_key, request_digest=request_digest,
                        holder_token=started.holder_token, until=retry.wait_until,
                        reason=retry.reason,
                    )
                    raise PreparationDeferred(retry.wait_until, retry.reason, committed=True)
                _accept_reply(checkpoints, label_key, request_digest, started,
                              ProviderReply("not_sent", None, retry.reason), effective_policy)
                return None, retry.reason, effective_policy
            if reply.status != "replied":
                checkpoints.mark_unknown("labels", label_key, request_digest=request_digest,
                                         holder_token=started.holder_token)
                raise LabelReplyRejected("ambiguous-label-delivery")
            _accept_reply(checkpoints, label_key, request_digest, started, reply, effective_policy)
            response = reply.response
        try:
            parsed = validate_response(response, cues, duration)
            reason = restriction_reason
            if initial_decision is not None and initial_decision is not NotSentReason.DAILY_CAP:
                reason = initial_decision.value
            return (None, reason, effective_policy) if reason is not None else (parsed, None, effective_policy)
        except LabelReplyRejected:
            raise
        except (TypeError, ValueError, OverflowError):
            raise LabelReplyRejected("unusable_answer") from None


def _accept_reply(checkpoints: StageCheckpoints, key: str, request_digest: str,
                  holder: ExternalRequest, reply: ProviderReply,
                  effective_policy: LabelPolicy) -> None:
    payload = {
        "status": reply.status,
        "reason": _safe_label_error(reply.reason or "unusable_answer"),
        "response": reply.response,
        "effectivePolicy": _serialize_label_policy(effective_policy),
    }
    checkpoints.accept_external("labels", key, request_digest=request_digest,
                                holder_token=holder.holder_token, reply=payload)


def _record_label_decision(checkpoints: StageCheckpoints, key: str, request_digest: str,
                           reason: str, effective_policy: LabelPolicy) -> None:
    """Persist a terminal no-send decision before rendering its kept original."""
    checkpoints.write("labels", key, {
        "requestDigest": request_digest,
        "reply": _not_sent_reply(reason, effective_policy),
    }, state="accepted")


def _not_sent_reply(reason: str, effective_policy: LabelPolicy) -> dict:
    return {
        "status": "not_sent", "reason": _safe_label_error(reason), "response": None,
        "effectivePolicy": _serialize_label_policy(effective_policy),
    }


def _serialize_label_policy(policy: LabelPolicy) -> dict[str, bool]:
    """Persist only the bounded permissions that affect audio cuts."""
    return {
        "removeAds": policy.remove_ads,
        "removeSelfPromotion": policy.remove_self_promotion,
        "adFree": policy.ad_free,
    }


def _stored_label_policy(reply: dict, fallback: LabelPolicy) -> LabelPolicy:
    """Decode saved cut permissions, denying self-promo cuts for legacy replies."""
    saved = reply.get("effectivePolicy")
    if not isinstance(saved, dict):
        return LabelPolicy(
            fallback.remove_ads, False, fallback.ad_free, fallback.switch_on,
            fallback.has_key, fallback.approved_feed, fallback.daily_cap_reached,
        )
    remove_ads = saved.get("removeAds")
    remove_self_promotion = saved.get("removeSelfPromotion")
    ad_free = saved.get("adFree")
    if any(type(value) is not bool for value in (remove_ads, remove_self_promotion, ad_free)):
        raise LabelReplyRejected("unusable_answer")
    return LabelPolicy(
        remove_ads, remove_self_promotion, ad_free, fallback.switch_on,
        fallback.has_key, fallback.approved_feed, fallback.daily_cap_reached,
    )


def _policy_restriction_key(label_key: str, restriction: str) -> str:
    return hashlib.sha256((label_key + "\n" + restriction).encode("utf-8")).hexdigest()


def _record_replay_restrictions(checkpoints: StageCheckpoints, label_key: str,
                                request_digest: str, accepted: LabelPolicy,
                                current: LabelPolicy,
                                decision: NotSentReason | None) -> None:
    """Persist any narrower trusted permission seen while consuming a reply."""
    if decision is not None and decision is not NotSentReason.DAILY_CAP:
        _record_policy_restriction(
            checkpoints, label_key, request_digest, "ad-cut", reason=decision.value,
        )
        return
    if accepted.remove_ads and (not current.remove_ads or current.ad_free):
        _record_policy_restriction(
            checkpoints, label_key, request_digest, "ad-cut", reason="ad-removal-off",
        )
    if accepted.remove_self_promotion and not current.remove_self_promotion:
        _record_policy_restriction(
            checkpoints, label_key, request_digest, "house-promo",
        )


def _record_policy_restriction(checkpoints: StageCheckpoints, label_key: str,
                               request_digest: str, restriction: str,
                               *, reason: str | None = None) -> None:
    key = _policy_restriction_key(label_key, restriction)
    payload = {"requestDigest": request_digest, "allow": False}
    if reason is not None:
        payload["reason"] = _safe_label_error(reason)
    prior = checkpoints.read("label-policy", key)
    if prior is not None:
        if (prior.state != "accepted" or prior.payload.get("requestDigest") != request_digest
                or prior.payload.get("allow") is not False):
            raise CheckpointRejected("label_policy_restriction_conflict")
        return
    checkpoints.write("label-policy", key, payload, state="accepted")


def _apply_replay_restrictions(checkpoints: StageCheckpoints, label_key: str,
                               request_digest: str,
                               policy: LabelPolicy) -> tuple[LabelPolicy, str | None]:
    """Intersect durable recovery restrictions so later policy cannot broaden cuts."""
    result = policy
    reason: str | None = None
    for restriction in ("ad-cut", "house-promo"):
        checkpoint = checkpoints.read("label-policy", _policy_restriction_key(label_key, restriction))
        if checkpoint is None:
            continue
        if (checkpoint.state != "accepted"
                or checkpoint.payload.get("requestDigest") != request_digest
                or checkpoint.payload.get("allow") is not False):
            raise CheckpointRejected("label_policy_restriction_conflict")
        if restriction == "ad-cut":
            stored_reason = checkpoint.payload.get("reason")
            reason = (_safe_label_error(stored_reason) if isinstance(stored_reason, str)
                      else "ad-removal-off")
            result = LabelPolicy(
                False, False, result.ad_free, result.switch_on, result.has_key,
                result.approved_feed, result.daily_cap_reached,
            )
        else:
            result = LabelPolicy(
                result.remove_ads, False, result.ad_free, result.switch_on,
                result.has_key, result.approved_feed, result.daily_cap_reached,
            )
    return result, reason


def _speech_from_checkpoint(payload: dict, expected_hashes: dict[str, str],
                            expected_source_hash: str) -> SpeechTranscript:
    if (set(payload) != {"sourceHash", "modelSHA256", "durationSeconds", "tokens"}
            or payload["sourceHash"] != expected_source_hash
            or payload["modelSHA256"] != expected_hashes or not isinstance(payload["tokens"], list)):
        raise ValueError("speech_checkpoint_invalid")
    duration = _finite_duration(payload["durationSeconds"])
    tokens: list[TimedToken] = []
    for row in payload["tokens"]:
        if not isinstance(row, dict) or set(row) != {"text", "startSeconds", "endSeconds"}:
            raise ValueError("speech_checkpoint_invalid")
        if not isinstance(row["text"], str):
            raise ValueError("speech_checkpoint_invalid")
        start, end = _finite_duration_value(row["startSeconds"]), _finite_duration_value(row["endSeconds"])
        tokens.append(TimedToken(row["text"], start, end))
    cues = build_cues(tokens, duration)
    text = " ".join(cue.text for cue in cues)
    return SpeechTranscript(duration, tuple(tokens), tuple(cues), text, expected_hashes)


def _default_label_policy(policy: dict) -> LabelPolicy:
    return LabelPolicy(remove_ads=policy.get("removeAds") is True, remove_self_promotion=False,
                       ad_free=policy.get("adFree") is True, switch_on=False,
                       has_key=False, approved_feed=policy.get("cloudLabellingApproved") is True,
                       daily_cap_reached=False)


def _intersect_label_policy(initial: LabelPolicy, current: LabelPolicy) -> LabelPolicy:
    """Keep only permissions still present at the final trusted policy read."""
    return LabelPolicy(
        remove_ads=initial.remove_ads and current.remove_ads,
        remove_self_promotion=initial.remove_self_promotion and current.remove_self_promotion,
        ad_free=initial.ad_free or current.ad_free,
        switch_on=initial.switch_on and current.switch_on,
        has_key=initial.has_key and current.has_key,
        approved_feed=initial.approved_feed and current.approved_feed,
        daily_cap_reached=initial.daily_cap_reached or current.daily_cap_reached,
    )


def _label_request(show_title: str, policy: dict, cues: list[Cue]) -> tuple[str, str]:
    """Bind label work to the exact prompt, cue digest, and signed policy version."""
    cue_hash = cue_digest(cues)
    prompt = build_prompt(show_title, cues)
    policy_version = policy.get("policyVersion")
    if type(policy_version) is not str or not policy_version:
        raise ValueError("invalid_policy_version")
    request_digest = hashlib.sha256(
        (policy_version + "\n" + PROMPT_VERSION + "\n" + cue_hash + "\n" + prompt).encode("utf-8")
    ).hexdigest()
    label_key = hashlib.sha256((policy_version + "\n" + request_digest).encode("utf-8")).hexdigest()
    return request_digest, label_key


def _milliseconds(value: datetime) -> int:
    """Use the same UTC epoch-millisecond truncation as durable lease records."""
    if value.tzinfo is None or value.utcoffset() is None:
        raise ValueError("invalid_retry_clock")
    return int(value.astimezone(timezone.utc).timestamp() * 1000)


def _retry(*, failure: str, policy: dict, clock: Callable[[], datetime],
           retry_after_seconds: float | None):
    """Resolve a bounded no-send retry using persisted deferral state."""
    aliases = {
        "provider-unavailable": "temporary", "provider-rate-limited": "rate-limited",
        "provider-usage-limit": "usage-limit", "provider-key-rejected": "key-rejected",
        "key-rejected": "key-rejected", "provider-model-unavailable": "model-unavailable",
        "daily-request-cap": "daily-cap",
    }
    failure = aliases.get(failure, failure)
    if failure in {"provider-disabled", "provider-paused"}:
        return RetryResult(None, failure)
    if failure in {"key-rejected", "model-unavailable", "unusable-answer",
                   "command-line-tool-unavailable"}:
        return retry_decision(
            failure=failure, now=clock(), deferral_count=0, first_deferred_at=None,
            wait_limit_seconds=7200,
        )
    if failure not in {"temporary", "rate-limited", "usage-limit", "daily-cap"}:
        failure = "unusable-answer"

    now = clock()
    count = policy.get("deferralCount", 0)
    if type(count) is not int or not 0 <= count < 2**63:
        raise ValueError("invalid_deferral_count")
    if count >= MAX_DEFERRED_DELAYS:
        return RetryResult(None, "wait-limit")
    first_ms = policy.get("firstDeferredAtMilliseconds")
    first = _datetime_from_milliseconds(first_ms) if first_ms is not None else None
    paused_ms = policy.get("providerPausedSinceMilliseconds")
    paused = _datetime_from_milliseconds(paused_ms) if paused_ms is not None else None
    retry_after = retry_after_seconds
    if type(retry_after) not in (int, float):
        retry_after = None
    timezone_name = policy.get("timezone", "UTC")
    if type(timezone_name) is not str:
        timezone_name = "UTC"
    return retry_decision(
        failure=failure, now=now, deferral_count=count, first_deferred_at=first,
        wait_limit_seconds=7200, retry_after_seconds=retry_after,
        paused_since=paused, timezone_name=timezone_name,
    )


def _datetime_from_milliseconds(value: object) -> datetime:
    if type(value) is not int or not -(2**63) <= value < 2**63:
        raise ValueError("invalid_deferral_timestamp")
    try:
        return datetime.fromtimestamp(value / 1000, timezone.utc)
    except (OverflowError, OSError, ValueError) as error:
        raise ValueError("invalid_deferral_timestamp") from error


def _safe_label_error(value: str) -> str:
    mapping = {
        "prompt_version_mismatch": "prompt-version-mismatch",
        "cue_digest_mismatch": "cue-digest-mismatch",
        "ambiguous-label-delivery": "ambiguous-label-delivery",
    }
    safe_reasons = {
        "key-rejected", "model-unavailable", "unusable-answer", "command-line-tool-unavailable",
        "provider-key-rejected", "provider-disabled", "provider-unavailable",
        "provider-rate-limited", "provider-usage-limit", "daily-cap", "daily-request-cap",
        "wait-limit", "provider-paused", "prompt-version-mismatch", "cue-digest-mismatch",
        "ad-removal-off", "switch-off", "no-key", "not-confirmed",
    }
    return mapping.get(value, value if value in safe_reasons else "unusable-answer")


def _outcome_rows(parsed: ParsedLabels | None, timeline: Timeline) -> tuple[list[dict], list[dict]]:
    accepted = []
    rejected = []
    if parsed is not None:
        for item in parsed.breaks:
            disposition = "kept"
            if item.label == "must-cut" and any(start <= item.start and end >= item.end
                                                 for start, end in timeline.cuts):
                disposition = "cut"
            accepted.append({
                "startSegment": item.start_segment, "endSegment": item.end_segment,
                "startSeconds": item.start, "endSeconds": item.end,
                "kind": item.kind, "label": item.label,
                "disposition": disposition, "reason": None,
            })
        for item in parsed.rejected:
            rejected.append({"startSegment": item.start_segment, "endSegment": item.end_segment,
                             "reason": item.reason})
    return accepted, rejected


def _whole_timeline(duration: float, status: str, reason: str) -> Timeline:
    return Timeline(duration, (), (KeepInterval(0.0, duration, 0.0),), status, reason)


def _timeline_dict(timeline: Timeline, keeps: list[dict[str, float]]) -> dict[str, object]:
    return {
        "durationSeconds": timeline.duration,
        "outcome": timeline.outcome, "reason": timeline.reason,
        "cuts": [[round(start, 3), end if end == timeline.duration else round(end, 3)]
                 for start, end in timeline.cuts],
        "keeps": keeps,
        "removedSeconds": round(sum(end - start for start, end in timeline.cuts), 3),
        "renderedDurationSeconds": round(timeline.rendered_duration, 3),
    }


def _runtime_provenance(speech: OfflineSpeechEngine, policy: dict) -> dict[str, object]:
    try:
        import numpy
        import sherpa_onnx
    except ImportError as error:
        raise RuntimeError("pinned_speech_runtime_missing") from error
    return provenance(model_hashes=speech.model_hashes, policy=policy,
                      sherpa_version=sherpa_onnx.__version__, numpy_version=numpy.__version__,
                      ffmpeg_version=ffmpeg.version())


def _finite_duration(value: object) -> float:
    if type(value) is int:
        if not 0 < value < 12 * 60 * 60:
            raise ValueError("speech_checkpoint_invalid")
        return float(value)
    if (type(value) is not float or not math.isfinite(value) or value <= 0
            or value >= 12 * 60 * 60):
        raise ValueError("speech_checkpoint_invalid")
    return value


def _finite_duration_value(value: object) -> float:
    if type(value) is int:
        if abs(value) > 1_000_000_000:
            raise ValueError("speech_checkpoint_invalid")
        return float(value)
    if type(value) is not float or not math.isfinite(value):
        raise ValueError("speech_checkpoint_invalid")
    return value
