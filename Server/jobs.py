"""Worker-facing callable that pins source, renders, and conditionally publishes."""

from __future__ import annotations

import hashlib
import json
import sqlite3
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Callable

from Server.authority_snapshot import make_snapshot
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.audio import AudioRejected
from Server.checkpoints import StageCheckpoints
from Server.cleanup import (CandidateRejected, PreparedArtifactRegistry,
                            revision_object_key as _revision_object_key)
from Server.ffmpeg import FFmpegRejected
from Server.identity import derive_podcast_revision
from Server.leases import Lease, LeaseManager, LeaseRejected, _utc_milliseconds
from Server.objects import LocalSyntheticObjectStore, ObjectConflict
from Server.originals import OriginalManager, OriginalRejected, PinnedOriginal
from Server.render import PreparationDeferred, PreparationParked
from Server.service_access import ServiceAccess, ServiceAccessRejected, WorkerCapability
from Server.manifest import validate_manifest
from Server.storage import ImmutableObjectStore, RenderedAsset, Renderer
from Server.store import ensure_schema, policy_version, read_rules, scope_key
from Server.runtime import RuntimeRejected


MAX_RENDER_BYTES = 250 * 1024 * 1024


@dataclass(frozen=True, slots=True)
class JobResult:
    """Safe bounded result; contains no URLs, prompts or source diagnostics."""

    state: str
    episode_id: str | None = None
    revision_id: str | None = None
    error_code: str | None = None


class WorkerService:
    """Callable worker interface for the next isolated Linux render task."""

    def __init__(self, *, store: SQLiteAuthorityStore, object_store: ImmutableObjectStore,
                 local_objects: LocalSyntheticObjectStore, lease_manager: LeaseManager,
                 originals: OriginalManager, service_access: ServiceAccess,
                 renderer: Renderer, clock: Callable[[], datetime],
                 allow_synthetic_renderer_fixtures: bool = False,
                 allow_fixture_label_provider: bool = False) -> None:
        self._store = store
        self._object_store = object_store
        self._local_objects = local_objects
        self._leases = lease_manager
        self._originals = originals
        self._access = service_access
        self._renderer = renderer
        self._clock = clock
        self._allow_synthetic_fixtures = allow_synthetic_renderer_fixtures
        self._allow_fixture_provider = allow_fixture_label_provider
        self._artifact_registry = PreparedArtifactRegistry(
            store=store, lease_manager=lease_manager,
            service_access=service_access, clock=clock,
        )

    def run_one(self, scope: dict[str, object], capability: WorkerCapability,
                *, request_id: str) -> JobResult:
        """Run one lease using an injected real renderer and approved fetcher."""
        self._access.require_worker(capability, scope=scope)
        lease = self._leases.claim_next(scope, capability, request_id=request_id)
        if lease is None:
            return JobResult("idle")
        try:
            if not self._leases.begin_execution(lease, capability):
                return JobResult("already_running", lease.episode_id)
        except (AuthorityRejected, LeaseRejected, ServiceAccessRejected):
            return JobResult("stale", lease.episode_id, error_code="work_fenced")
        try:
            rendered: RenderedAsset | None = None
            active_lease = [lease]
            if (getattr(self._renderer, "label_provider_id", "disabled") == "fixture"
                    and not self._allow_fixture_provider):
                if not self._fail(lease, capability, "held_for_review"):
                    return JobResult("stale", lease.episode_id, error_code="work_fenced")
                return JobResult("held_for_review", lease.episode_id, error_code="provider-disabled")
            original = self._originals.ensure_pinned(lease, capability)
            self._leases.record_progress(lease, capability, completed=1, total=3,
                                         message="original_pinned")
            policy = self._load_policy(lease, capability)
            original_path = self._local_objects.path_for(original.version.key)
            if not self._local_objects.verify(original.version):
                raise OriginalRejected("pinned_original_lost_requires_explicit_action")
            checkpoints = StageCheckpoints(store=self._store, lease_manager=self._leases,
                                           service_access=self._access, lease=lease,
                                           capability=capability, clock=self._clock)
            def progress(*, completed: int, total: int, message: str) -> None:
                current = active_lease[0]
                now_ms = _utc_milliseconds(self._clock())
                if now_ms >= current.expires_at_ms - 60_000:
                    current = self._leases.renew(current, capability)
                    active_lease[0] = current
                    checkpoints.update_lease(current)
                safe_total = max(1, min(total, 1_000_000_000))
                safe_completed = min(max(0, completed), safe_total)
                safe_message = message if message in {
                    "rendering", "waiting", "publishing", "transcribed-samples", "prepared-bytes",
                } else "rendering"
                self._leases.record_progress(current, capability, completed=safe_completed,
                                             total=safe_total, message=safe_message)

            rendered = self._renderer.render(
                original=original_path, source_media_type=original.content_type,
                source_version=original.version, source_etag=original.etag,
                episode_id=lease.episode_id, policy=policy, lease_token=lease.token,
                checkpoints=checkpoints, progress=progress,
            )
            lease = active_lease[0]
            self._verify_rendered(rendered, lease)
            revision_id = derive_podcast_revision(lease.episode_id, "sha256:" + rendered.content_sha256)
            revision_key = _revision_object_key(lease.scope, revision_id)
            self._artifact_registry.reserve(
                lease, capability, revision_id=revision_id, object_key=revision_key,
                content_hash=rendered.content_sha256, byte_count=rendered.byte_count,
                source_hash="sha256:" + original.version.content_sha256,
                pipeline_revision=rendered.pipeline_revision,
            )
            pinned_revision = self._object_store.put_generation_zero(revision_key, rendered.path)
            if (pinned_revision.content_sha256 != rendered.content_sha256
                    or pinned_revision.byte_count != rendered.byte_count
                    or not self._object_store.verify(pinned_revision)):
                raise ObjectConflict("revision generation-zero winner differs")
            self._artifact_registry.mark_uploaded(
                lease, capability, version=pinned_revision, revision_id=revision_id,
                content_hash=rendered.content_sha256, byte_count=rendered.byte_count,
                source_hash="sha256:" + original.version.content_sha256,
                pipeline_revision=rendered.pipeline_revision,
            )
            self._leases.record_progress(lease, capability, completed=2, total=3, message="publishing")
            if not self._local_objects.verify(original.version):
                raise OriginalRejected("pinned_original_lost_requires_explicit_action")
            committed_revision = self._publish(lease, capability, revision_id, rendered,
                                               pinned_revision, original)
            return JobResult("complete", lease.episode_id, committed_revision)
        except OriginalRejected as error:
            lease = active_lease[0] if "active_lease" in locals() else lease
            if not self._fail(lease, capability, "held_for_review"):
                return JobResult("stale", lease.episode_id, error_code="work_fenced")
            code = ("unsupported-audio-type" if str(error) == "unsupported_audio_type" else
                    str(error) if str(error) == "pinned_original_lost_requires_explicit_action" else
                    "original_refused")
            return JobResult("held_for_review", lease.episode_id, error_code=code)
        except PreparationParked as error:
            lease = active_lease[0] if "active_lease" in locals() else lease
            if not self._fail(lease, capability, "held_for_review"):
                return JobResult("stale", lease.episode_id, error_code="work_fenced")
            return JobResult("held_for_review", lease.episode_id, error_code=error.reason)
        except PreparationDeferred as error:
            lease = active_lease[0] if "active_lease" in locals() else lease
            if not error.committed:
                try:
                    self._leases.defer(lease, capability, until=error.until, reason=error.reason)
                except LeaseRejected as rejected:
                    if str(rejected) == "deferral_limit" and self._fail(lease, capability, "held_for_review"):
                        return JobResult("held_for_review", lease.episode_id, error_code="wait-limit")
                    return JobResult("stale", lease.episode_id, error_code="work_fenced")
                except (AuthorityRejected, ServiceAccessRejected):
                    return JobResult("stale", lease.episode_id, error_code="work_fenced")
            return JobResult("deferred", lease.episode_id, error_code=error.reason)
        except CandidateRejected as error:
            lease = active_lease[0] if "active_lease" in locals() else lease
            if not self._fail(lease, capability, "held_for_review"):
                return JobResult("stale", lease.episode_id, error_code="work_fenced")
            code = str(error) if str(error) in {
                "candidate_cleanup_in_progress", "candidate_identity_conflict", "candidate_in_use",
                "candidate_referenced", "candidate_artifact_mismatch", "candidate_reservation_missing",
                "candidate_publication_mismatch", "candidate_publication_race",
            } else "candidate_refused"
            return JobResult("held_for_review", lease.episode_id, error_code=code)
        except (AudioRejected, FFmpegRejected, RuntimeRejected) as error:
            code = _permanent_media_error_code(error)
            lease = active_lease[0] if "active_lease" in locals() else lease
            if code is None:
                if not self._fail(lease, capability, "retrying"):
                    return JobResult("stale", lease.episode_id, error_code="work_fenced")
                return JobResult("retrying", lease.episode_id, error_code="worker_stage_failed")
            if not self._fail(lease, capability, "held_for_review"):
                return JobResult("stale", lease.episode_id, error_code="work_fenced")
            return JobResult("held_for_review", lease.episode_id, error_code=code)
        except (AuthorityRejected, LeaseRejected, ServiceAccessRejected):
            return JobResult("stale", lease.episode_id, error_code="work_fenced")
        except Exception:
            lease = active_lease[0] if "active_lease" in locals() else lease
            if not self._fail(lease, capability, "retrying"):
                return JobResult("stale", lease.episode_id, error_code="work_fenced")
            return JobResult("retrying", lease.episode_id, error_code="worker_stage_failed")
        finally:
            if rendered is not None and rendered.temporary_output:
                rendered.path.unlink(missing_ok=True)

    def _load_policy(self, lease: Lease, capability: WorkerCapability) -> dict:
        now_ms = _utc_milliseconds(self._clock())

        def read(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            self._leases.validate_fence(connection, lease, capability, scope, snapshot, now_ms)
            policy = next(record["policy"] for record in snapshot["records"] if record["kind"] == "policy")
            episode = connection.execute(
                "SELECT title FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=?",
                (*scope_key(scope), lease.episode_id),
            ).fetchone()
            if episode is None:
                raise LeaseRejected("catalog_changed")
            intent = connection.execute(
                "SELECT deferral_count,first_deferred_at_ms FROM feed_intents WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state='leased'",
                (*scope_key(scope), lease.episode_id, lease.intent_id),
            ).fetchone()
            if intent is None:
                raise LeaseRejected("intent_fenced")
            rules = read_rules(connection, scope)
            return {**policy, "rules": [
                {"id": rule.rule_id, "field": rule.field, "includePattern": rule.include_pattern,
                 "excludePattern": rule.exclude_pattern, "action": rule.action, "enabled": rule.enabled}
                for rule in rules
            ], "policyVersion": policy_version(connection, scope, snapshot), "showTitle": episode["title"],
                "deferralCount": intent["deferral_count"],
                "firstDeferredAtMilliseconds": intent["first_deferred_at_ms"]}

        return self._store.with_active_scope_transaction(lease.scope, read)

    @staticmethod
    def _verify_rendered(rendered: RenderedAsset, lease: Lease) -> None:
        if (not isinstance(rendered, RenderedAsset) or not rendered.path.is_file()
                or rendered.path.is_symlink() or type(rendered.test_fixture) is not bool
                or rendered.byte_count <= 0 or rendered.byte_count > MAX_RENDER_BYTES
                or rendered.policy_version != lease.policy_version or not rendered.pipeline_revision
                or type(rendered.temporary_output) is not bool or len(rendered.content_sha256) != 64
                or any(character not in "0123456789abcdef" for character in rendered.content_sha256)):
            raise ValueError("invalid renderer output")
        digest = hashlib.sha256()
        total = 0
        with rendered.path.open("rb") as reader:
            while chunk := reader.read(64 * 1024):
                digest.update(chunk)
                total += len(chunk)
        if digest.hexdigest() != rendered.content_sha256 or total != rendered.byte_count:
            raise ValueError("renderer output verification failed")

    def _publish(self, lease: Lease, capability: WorkerCapability, revision_id: str,
                 rendered: RenderedAsset, version, original: PinnedOriginal) -> str:
        self._access.require_worker(capability, scope=lease.scope)
        if not self._local_objects.verify(original.version) or not self._object_store.verify(version):
            raise OriginalRejected("pinned_artifact_lost_requires_explicit_action")
        expected_source = {
            "sha256": "sha256:" + original.version.content_sha256,
            "byteCount": original.version.byte_count,
            "etag": original.etag,
        }
        duration_seconds = rendered.duration_seconds
        if duration_seconds is None and rendered.test_fixture and self._allow_synthetic_fixtures:
            duration_seconds = 1.0
        expected_audio = {"sha256": version.content_sha256, "byteCount": version.byte_count,
                          "mediaType": "audio/mpeg", "durationSeconds": duration_seconds}
        manifest_value = rendered.manifest
        if manifest_value is None and rendered.test_fixture and self._allow_synthetic_fixtures:
            manifest_value = _synthetic_fixture_manifest(
                episode_id=lease.episode_id, policy_version=lease.policy_version,
                source=expected_source, audio=expected_audio,
            )
        if manifest_value is None or duration_seconds is None:
            raise ValueError("renderer_manifest_missing")
        manifest_bytes, manifest_hash = validate_manifest(
            manifest_value, episode_id=lease.episode_id, policy_version=lease.policy_version,
            expected_source=expected_source, expected_audio=expected_audio,
            allow_synthetic_fixture=rendered.test_fixture and self._allow_synthetic_fixtures,
            allow_fixture_provider=self._allow_fixture_provider,
        )
        if rendered.manifest_sha256 is not None and rendered.manifest_sha256 != manifest_hash:
            raise ValueError("renderer_manifest_digest_mismatch")

        def publish(connection: sqlite3.Connection, scope: dict, snapshot: dict):
            now_ms = _utc_milliseconds(self._clock())
            self._leases.validate_fence(connection, lease, capability, scope, snapshot, now_ms)
            ensure_schema(connection)
            duplicate = connection.execute(
                "SELECT revision_id,manifest_sha256,content_hash,byte_count,source_hash FROM feed_revisions "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND episode_id=? AND intent_id=? AND policy_version=?",
                (*scope_key(scope), lease.episode_id, lease.intent_id, lease.policy_version),
            ).fetchone()
            if duplicate is not None:
                if (duplicate["revision_id"] != revision_id or duplicate["manifest_sha256"] != manifest_hash
                        or duplicate["content_hash"] != "sha256:" + version.content_sha256
                        or duplicate["byte_count"] != version.byte_count
                        or duplicate["source_hash"] != expected_source["sha256"]):
                    raise LeaseRejected("revision_conflict")
                return revision_id
            try:
                self._artifact_registry.verify_for_publication(
                    connection, scope, lease, version, revision_id=revision_id,
                    source_hash=expected_source["sha256"],
                    pipeline_revision=rendered.pipeline_revision,
                )
            except CandidateRejected:
                raise
            source_row = connection.execute(
                "SELECT object_key,generation,content_hash,byte_count,etag,content_type FROM feed_originals "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=?",
                (*scope_key(scope), lease.episode_id, lease.intent_id),
            ).fetchone()
            if (source_row is None or source_row["object_key"] != original.version.key
                    or source_row["generation"] != original.version.generation
                    or source_row["content_hash"] != expected_source["sha256"]
                    or source_row["byte_count"] != expected_source["byteCount"]
                    or source_row["etag"] != expected_source["etag"]
                    or source_row["content_type"] != original.content_type):
                raise LeaseRejected("original_manifest_binding_mismatch")
            records = [json.loads(json.dumps(record)) for record in snapshot["records"]]
            found = False
            for record in records:
                if record["kind"] == "episode" and record["id"] == lease.episode_id:
                    if record["episode"].get("preparedRevisionID") not in {None, revision_id}:
                        raise LeaseRejected("revision_conflict")
                    record["episode"]["preparedRevisionID"] = revision_id
                    found = True
                    break
            if not found:
                raise LeaseRejected("episode_missing")
            replacement = make_snapshot(scope, records)
            cursor = connection.execute(
                "UPDATE feed_catalog SET prepared_revision_id=?,lifecycle='ready' WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=? AND eligibility='eligible' AND decision<>'skip' "
                "AND ((?='manual' AND decision IN ('keep','undecided')) OR (?<>'manual' AND decision='keep'))",
                (revision_id, *scope_key(scope), lease.episode_id,
                 lease.intent_kind, lease.intent_kind),
            )
            if cursor.rowcount != 1:
                raise LeaseRejected("catalog_changed")
            connection.execute(
                "INSERT INTO feed_revisions(owner_id,project_id,feed_id,epoch,episode_id,intent_id,policy_version,revision_id,object_key,generation,content_hash,byte_count,pipeline_revision,source_hash,published_at_ms,manifest_json,manifest_sha256,duration_ms) "
                "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (*scope_key(scope), lease.episode_id, lease.intent_id, lease.policy_version,
                 revision_id, version.key, version.generation, "sha256:" + version.content_sha256,
                 version.byte_count, rendered.pipeline_revision, expected_source["sha256"], now_ms,
                 manifest_bytes.decode("utf-8"), manifest_hash, int(round(duration_seconds * 1000))),
            )
            self._artifact_registry.consume_for_publication(
                connection, scope, lease, version, revision_id=revision_id,
                source_hash=expected_source["sha256"],
                pipeline_revision=rendered.pipeline_revision,
            )
            self._store.replace_active_snapshot(connection, scope, snapshot["digest"], replacement)
            connection.execute("UPDATE feed_leases SET status='complete',updated_at_ms=? WHERE token=? AND attempt=? AND status='leased'",
                               (now_ms, lease.token, lease.attempt))
            connection.execute("UPDATE feed_intents SET state='complete' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=? AND intent_id=? AND state='leased'",
                               (*scope_key(scope), lease.episode_id, lease.intent_id))
            connection.execute(
                "INSERT INTO feed_work_events(owner_id,project_id,feed_id,epoch,episode_id,intent_id,state,progress_units,progress_total,message,created_at_ms) "
                "VALUES(?,?,?,?,?,?,'complete',3,3,'complete',?)",
                (*scope_key(scope), lease.episode_id, lease.intent_id, now_ms),
            )
            return revision_id

        return self._store.with_active_scope_transaction(lease.scope, publish)

    def _fail(self, lease: Lease, capability: WorkerCapability, outcome: str) -> bool:
        try:
            self._leases.finish(lease, capability, outcome=outcome)
            return True
        except (AuthorityRejected, LeaseRejected, ServiceAccessRejected):
            # A changed epoch, cancellation, or expired attempt already fenced
            # this worker. No stale retry state is written here.
            return False


def _synthetic_fixture_manifest(*, episode_id: str, policy_version: str,
                                source: dict[str, object], audio: dict[str, object]) -> dict[str, object]:
    """Create an explicit test-only ready envelope for the legacy renderer stub."""
    import hashlib

    duration = 1.0
    runtime = {
        "engineVersion": "synthetic-renderer-fixture-v1", "architecture": "test-fixture",
        "pythonVersion": "test-fixture", "sherpaOnnxVersion": "not-loaded",
        "numpyVersion": "not-loaded", "ffmpegVersion": "not-used",
        "modelID": "none", "modelRevision": "none", "modelSHA256": {},
        "promptVersion": "not-used",
    }

    encoded_runtime = json.dumps(runtime, sort_keys=True, separators=(",", ":"),
                                 ensure_ascii=False, allow_nan=False).encode("utf-8")
    return {
        "manifestVersion": 1, "episodeID": episode_id,
        "revisionID": derive_podcast_revision(episode_id, "sha256:" + str(audio["sha256"])),
        "policyVersion": policy_version, "testFixture": True,
        "source": source,
        "audio": {**audio, "durationSeconds": duration},
        "durationSeconds": duration,
        "transcript": [{"startSeconds": 0.1, "endSeconds": 0.9, "text": "Synthetic fixture audio."}],
        "chapters": [],
        "timeline": {"durationSeconds": duration, "outcome": "disabled", "reason": "provider-disabled",
                     "cuts": [], "keeps": [{"startSeconds": 0.0, "endSeconds": duration,
                                                "outputStartSeconds": 0.0}],
                     "removedSeconds": 0.0, "renderedDurationSeconds": duration},
        "outcome": {"status": "disabled", "reason": "provider-disabled", "breaks_proposed": 0,
                    "breaks_accepted": 0, "breaks_rejected": [], "labels": [],
                    "breaks_cut": 0, "original_kept": True, "warnings": []},
        "provenance": {"runtime": runtime,
                       "runtimeFingerprint": "sha256:" + hashlib.sha256(encoded_runtime).hexdigest(),
                       "policyVersion": policy_version, "labelProvider": "disabled", "labelModel": "none"},
    }


def _permanent_media_error_code(error: Exception) -> str | None:
    """Map deterministic input failures to fixed safe review reasons."""
    reason = str(error)
    if isinstance(error, AudioRejected):
        return {
            "unsupported_audio_type": "unsupported-audio-type",
            "invalid_source_audio": "invalid-source-audio",
            "source_audio_too_large": "source-audio-too-large",
        }.get(reason)
    if isinstance(error, FFmpegRejected) and reason in {"decoded_audio_empty", "ffmpeg_decode_failed"}:
        return "source-audio-decode-failed"
    if isinstance(error, RuntimeRejected):
        return {
            "speech_alignment_unavailable": "speech-alignment-unavailable",
            "speech_alignment_invalid": "speech-alignment-invalid",
            "invalid_pcm_alignment": "speech-alignment-invalid",
            "transcript_size_limit": "transcript-size-limit",
        }.get(reason)
    return None
