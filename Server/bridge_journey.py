"""Prepare one isolated Linux speech revision for real Swift consumers."""

from __future__ import annotations

import hashlib
import json
import os
import sys
import tempfile
import wave
from contextlib import ExitStack
from pathlib import Path
from typing import Any
from unittest.mock import patch


MAC_DEVICE = "mac-fixture-owner"
IOS_DEVICE = "ios-fixture-listener"
_DEVICE_ROLES = {MAC_DEVICE: "mac-owner", IOS_DEVICE: "ios-listener"}
_SPONSOR_COPIES = ("free sample", "free shipping")
_PROGRAM_MARKERS = {
    "free sample": ("science hour", "small village beside the sea", "marine biologist",
                    # "research station" became "research" under a newer container runtime.
                    "return to the research", "now back to the show"),
    "free shipping": ("coastal weather", "ferry", "now back to our forecast", "clear skies",
                      "thank you for listening"),
}


def sponsor_label(cues: list[Any]) -> tuple[str, str]:
    """Build a deterministic cut for either reviewed sponsor-copy variant."""
    from Server.speech_gate import _phrase_cue_range

    start_id, anchor_end_id = _phrase_cue_range(cues)
    anchor = " ".join(cue.text for cue in cues if start_id <= cue.id <= anchor_end_id).casefold()
    if "blue mountain coffee" not in anchor:
        raise ValueError("pinned sponsor anchor was not recognized")
    all_text = " ".join(cue.text for cue in cues).casefold()
    variant = next((phrase for phrase in _SPONSOR_COPIES if phrase in all_text), None)
    if variant is None:
        raise ValueError("pinned sponsor copy variant was not recognized")
    start_index = next(index for index, cue in enumerate(cues) if cue.id == start_id)
    end_id = None
    for width in range(1, min(len(cues), 5) + 1):
        for index in range(start_index, len(cues) - width + 1):
            phrase = " ".join(cue.text for cue in cues[index:index + width]).casefold()
            if variant in phrase:
                end_id = cues[index + width - 1].id
                break
        if end_id is not None:
            break
    if end_id is None or end_id < anchor_end_id:
        raise ValueError("pinned sponsor copy range is incomplete")
    reply = json.dumps({"breaks": [{
        "startSegment": start_id, "endSegment": end_id, "kind": "sponsor",
        "label": "must-cut", "advertisers": ["Blue Mountain Coffee"],
    }]})
    return reply, variant


class CloudJourney:
    """Keep worker, authority database, and object bytes alive for one bridge process."""

    def __init__(self, setup: Any, *, sample_path: Path, model_dir: Path) -> None:
        if (not isinstance(setup, dict) or set(setup) != {"issuerPublicKey", "deviceKeys"}
                or not isinstance(setup["issuerPublicKey"], bytes)
                or not isinstance(setup["deviceKeys"], dict)
                or set(setup["deviceKeys"]) != set(_DEVICE_ROLES)
                or any(not isinstance(value, bytes) or len(value) != 32
                       for value in setup["deviceKeys"].values())):
            raise ValueError("invalid journey setup")
        if sample_path.is_symlink() or not sample_path.is_file():
            raise ValueError("invalid journey sample")
        if model_dir.is_symlink() or not model_dir.is_dir():
            raise ValueError("invalid journey model")

        self._patches = ExitStack()
        self._temporary = None
        self._pilot = None
        self.service = None
        self.object_reader = None
        self.evidence: dict[str, Any] = {}
        self.scope: dict[str, Any] = {}
        self._prepared_counts: dict[str, int] = {}
        try:
            from Server import ffmpeg
            from Server.speech_gate import _verified_sample
            from Server.tests import test_jobs
            from Server.api import APIService
            from Server.media import LocalObjectRangeReader
            from Server.tokens import SyntheticTokenVerifier
            from Server.pilot_fixture import JourneyControls, OneFeedPilot

            pcm = _verified_sample(sample_path)
            source = self._encode_mp3(pcm, ffmpeg)
            self._temporary = tempfile.TemporaryDirectory(prefix="wilted-authority-test-cloud-journey-")
            root = Path(self._temporary.name) / "wilted-authority-test-store"
            self._patches.enter_context(patch.object(test_jobs, "ASSET_BYTES", source))
            self._pilot = OneFeedPilot(root, source)
            store = self._pilot.store
            self.scope = self._pilot.local_scope
            # Only the Mac owner key is provisioned. The phone must use the signed enroll route.
            store.provision_synthetic_device(
                device_id=MAC_DEVICE, owner_id=self.scope["ownerID"], project_id=self.scope["projectID"],
                public_key=setup["deviceKeys"][MAC_DEVICE], role=_DEVICE_ROLES[MAC_DEVICE],
            )
            object_root = root / "job-objects"
            self.object_reader = LocalObjectRangeReader(object_root)
            self.service = APIService(
                store, SyntheticTokenVerifier(setup["issuerPublicKey"]),
                project_id=self.scope["projectID"], object_reader=self.object_reader,
                allow_fixture_provider=True,
            )
            self._model_dir = model_dir
            self.controls = JourneyControls(
                store, self.scope, prepare=self.advance_and_prepare,
                verify_return=self.verify_returned_local_state,
            )
            self.evidence = {
                "ready": True, "journey": "awaiting-activation", "scope": self.scope,
                "catalogEmpty": True, "renderCount": 0, "duplicatePoll": False,
                "revisionCount": 0, "sourceFetchCount": 0,
            }
        except BaseException:
            self.close()
            raise

    def close(self) -> None:
        """Release the synthetic worker store when the bridge reaches EOF."""
        self._patches.close()
        if self._temporary is not None:
            self._temporary.cleanup()
            self._temporary = None

    def advance_and_prepare(self) -> dict[str, Any]:
        """Advance the fake clock, poll once plus duplicate, then run the Linux worker."""
        from Server import ffmpeg, render
        from Server.authority_store import SQLiteAuthorityStore
        from Server.label_policy import LabelPolicy
        from Server.providers import DeterministicFixtureProvider
        from Server.speech import OfflineSpeechEngine
        from Server.service_access import SERVICE_AUDIENCE, ServiceIdentity
        from Server.tokens import SyntheticTokenVerifier
        from Server.auth_fixture import SyntheticIssuer
        from Server.service_access import ServiceAccess
        from Server.feed_xml import parse_feed
        from Server.poll import apply_feed
        from Server.tests.test_lease import ASSETS

        if self.controls.state != "preparing":
            raise ValueError("journey control did not reserve preparation")
        pilot = self._pilot
        assert pilot is not None
        scope = dict(self.scope, epoch=self.scope["epoch"] + 1)
        _state, _baseline, snapshot_digest = pilot.initialize_active_feed(scope)
        empty = parse_feed(b"<rss><channel/></rss>", feed_url=pilot.feed_url,
                           allowed_enclosure_origins=frozenset(ASSETS))
        baseline = apply_feed(
            pilot.store, scope, parsed=empty, etag="journey-empty-local-baseline",
            now=pilot.clock(), expected_snapshot_digest=snapshot_digest,
        )
        empty_catalog_count = pilot.store.with_active_scope_transaction(
            scope, lambda connection, current, _snapshot: connection.execute(
                "SELECT COUNT(*) AS count FROM feed_catalog WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=?",
                (current["ownerID"], current["projectID"], current["feedID"], current["epoch"]),
            ).fetchone()["count"],
        )
        if baseline.item_count != 0 or baseline.duplicate_etag or empty_catalog_count != 0:
            raise ValueError("empty local baseline did not initialize cleanly")
        pilot.clock.advance_for_poll()
        issuer = SyntheticIssuer()
        scheduler = ServiceIdentity("scheduler-journey", "scheduler-journey-service", scope["projectID"])
        worker = ServiceIdentity("worker-journey", "worker-journey-service", scope["projectID"])
        access = ServiceAccess(
            verifier=SyntheticTokenVerifier(issuer.public_key, audience=SERVICE_AUDIENCE),
            scheduler=scheduler, worker=worker, scope=scope,
            clock=lambda: int(pilot.clock().timestamp()),
        )
        worker_token = issuer.issue(
            subject=worker.subject, project_id=worker.project_id, principal=worker.principal,
            audience=SERVICE_AUDIENCE, expires_at=int(pilot.clock().timestamp()) + 1800,
        )
        capability = access.authorize_worker(worker_token)
        case = pilot.worker_case(scope, access, capability)
        print("cloud-journey.progress duplicate-poll.begin", file=sys.stderr, flush=True)
        first_poll, duplicate_poll = case._poll_duplicate()
        if first_poll.duplicate_etag or not duplicate_poll.duplicate_etag:
            raise ValueError("duplicate poll contract failed")
        print("cloud-journey.progress duplicate-poll.complete", file=sys.stderr, flush=True)

        def label(cues: list[Any]) -> str:
            reply, self.sponsor_variant = sponsor_label(cues)
            return reply

        provider = DeterministicFixtureProvider(label)

        class MeasuredRenderer(render.LinuxPreparationRenderer):
            calls = 0

            def render(self, **kwargs):
                self.calls += 1
                progress = kwargs["progress"]

                def report(**row):
                    if row["message"] == "transcribed-samples":
                        print("cloud-journey.progress parakeet.transcription", file=sys.stderr, flush=True)
                    progress(**row)

                kwargs["progress"] = report
                result = super().render(**kwargs)
                print("cloud-journey.progress render.complete", file=sys.stderr, flush=True)
                return result

        renderer = MeasuredRenderer(
            model_dir=self._model_dir, provider=provider,
            speech_engine=OfflineSpeechEngine(self._model_dir),
            label_policy_for=lambda _scope: LabelPolicy(True, False, False, True, True, True, False),
            clock=pilot.clock,
        )

        print("cloud-journey.progress worker.begin", file=sys.stderr, flush=True)
        runner = pilot.worker(scope, access, renderer)
        result = runner.run_one(scope, capability, request_id="swift-bridge-first")
        print(f"cloud-journey.progress worker.outcome state={result.state}", file=sys.stderr, flush=True)
        if result.state != "complete":
            raise ValueError(f"linux worker did not complete: {result.state}")
        if not result.revision_id:
            raise ValueError("linux worker completed without a published revision")
        reopened = SQLiteAuthorityStore.for_synthetic_test_directory(pilot.root)
        recovered = pilot.worker(scope, access, renderer, store=reopened)
        for request_id in ("swift-bridge-first", "swift-bridge-recovery"):
            replay = recovered.run_one(scope, capability, request_id=request_id)
            if replay.state != "idle":
                raise ValueError("duplicate worker replay was not idle")
        _, second_duplicate_poll = case._poll_duplicate()
        if not second_duplicate_poll.duplicate_etag:
            raise ValueError("post-recovery feed poll was not duplicate")
        if (provider.request_count != 1 or renderer.calls != 1 or case.transport.asset_fetch_count != 1
                or case._revision_count(reopened) != 1):
            raise ValueError("worker did not remain single-render and idempotent")

        def inspect(connection, scope, _snapshot):
            revision = connection.execute(
                "SELECT * FROM feed_revisions WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                (scope["ownerID"], scope["projectID"], scope["feedID"], scope["epoch"]),
            ).fetchone()
            ready = connection.execute(
                "SELECT prepared_revision_id FROM feed_catalog WHERE lifecycle='ready' AND episode_id=?",
                (result.episode_id,),
            ).fetchone()
            original = connection.execute(
                "SELECT object_key FROM feed_originals WHERE episode_id=?", (result.episode_id,),
            ).fetchone()
            if revision is None or ready is None or original is None:
                raise ValueError("published media rows are incomplete")
            return dict(revision), ready["prepared_revision_id"], original["object_key"]

        row, ready_revision, original_key = reopened.with_active_scope_transaction(scope, inspect)
        if ready_revision != row["revision_id"] or result.revision_id != row["revision_id"]:
            raise ValueError("ready catalog does not pin the worker revision")
        original_path = case.object_store.path_for(original_key)
        output_path = case.object_store.path_for(row["object_key"])
        original_bytes, output_bytes = original_path.read_bytes(), output_path.read_bytes()
        manifest_json = row["manifest_json"]
        manifest = json.loads(manifest_json)
        transcript = " ".join(item["text"] for item in manifest["transcript"]).casefold()
        output_digest = hashlib.sha256(output_bytes).hexdigest()
        source_digest = hashlib.sha256(pilot.source).hexdigest()
        program_markers = _PROGRAM_MARKERS[self.sponsor_variant]
        if (original_bytes != pilot.source or output_bytes == original_bytes
                or row["source_hash"] != "sha256:" + source_digest
                or len(output_bytes) != row["byte_count"]
                or output_digest != row["content_hash"].removeprefix("sha256:")
                or hashlib.sha256(manifest_json.encode()).hexdigest() != row["manifest_sha256"]
                or not all(marker in transcript for marker in program_markers)
                or "blue mountain coffee" in transcript or self.sponsor_variant in transcript
                or manifest["outcome"]["breaks_cut"] != 1
                or renderer.calls != 1):
            raise ValueError("published bytes or sponsor cut did not verify")
        if ffmpeg.decode_duration(output_path, media_type="audio/mpeg") != manifest["audio"]["durationSeconds"]:
            raise ValueError("rendered duration does not match the manifest")

        self.scope = scope
        self._pilot.scope = scope
        self._pilot.renderer = renderer
        self._pilot.provider = provider
        self._pilot.access = access
        self._pilot.capability = capability
        self._pilot.case = case
        self._pilot.reopened = reopened
        self._pilot.revision_id = row["revision_id"]
        self._pilot.result_episode_id = result.episode_id
        self._pilot.last_poll_counts = (pilot.transport.feed_fetch_count,
                                        pilot.transport.asset_fetch_count)
        self._prepared_counts = {
            "sourceFetchCount": pilot.transport.asset_fetch_count,
            "feedFetchCount": pilot.transport.feed_fetch_count,
            "renderCount": renderer.calls,
            "revisionCount": case._revision_count(reopened),
        }
        self.evidence = {
            "ready": True, "journey": "prepared", "renderCount": renderer.calls,
            "duplicatePoll": True, "revisionCount": case._revision_count(reopened),
            "sourceFetchCount": pilot.transport.asset_fetch_count,
            "feedFetchCount": pilot.transport.feed_fetch_count,
            "catalogEmpty": False,
            "scope": self.scope,
            "episodeID": result.episode_id, "revisionID": row["revision_id"],
            "manifestSHA256": row["manifest_sha256"], "sha256": output_digest,
            "byteCount": row["byte_count"], "durationSeconds": manifest["audio"]["durationSeconds"],
            "sourceSHA256": source_digest,
            "sponsorVariant": self.sponsor_variant,
        }
        print("cloud-journey.progress published-and-recovered", file=sys.stderr, flush=True)
        return dict(self.evidence)

    def verify_returned_local_state(self) -> dict[str, Any]:
        """Confirm handback left one revision and did not schedule new worker work."""
        from Server.authority_store import AuthorityRejected

        if self.controls.state != "completing":
            raise ValueError("journey control did not reserve return verification")
        pilot = self._pilot
        assert pilot is not None
        before = self._prepared_counts
        try:
            pilot.case._poll_duplicate()
        except AuthorityRejected:
            poll_denied = True
        else:
            raise ValueError("scheduler poll was accepted after Local return")
        try:
            pilot.worker(pilot.scope, pilot.access, pilot.renderer).run_one(
                pilot.scope, pilot.capability, request_id="after-local-return-probe",
            )
        except AuthorityRejected:
            worker_denied = True
        else:
            raise ValueError("worker was accepted after Local return")
        actual = self._worker_counts(pilot)
        if actual != before:
            raise ValueError("worker activity changed after authority returned local")
        if not poll_denied or not worker_denied:
            raise ValueError("post-return scheduler and worker probes were not both denied")
        self.evidence = dict(self.evidence, journey="complete", returnedLocal=True,
                             noWorkAfterReturn=True)
        return {"ready": True, "journey": "complete", "returnedLocal": True,
                "noWorkAfterReturn": True, **actual}

    @staticmethod
    def _worker_counts(pilot) -> dict[str, int]:
        connection = pilot.store._connect()
        try:
            revisions = connection.execute(
                "SELECT COUNT(*) AS count FROM feed_revisions WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=?",
                (pilot.scope["ownerID"], pilot.scope["projectID"],
                 pilot.scope["feedID"], pilot.scope["epoch"]),
            ).fetchone()["count"]
        finally:
            connection.close()
        return {
            "sourceFetchCount": pilot.transport.asset_fetch_count,
            "feedFetchCount": pilot.transport.feed_fetch_count,
            "renderCount": pilot.renderer.calls,
            "revisionCount": revisions,
        }

    @staticmethod
    def _encode_mp3(pcm: bytes, ffmpeg) -> bytes:
        if not pcm or len(pcm) > 1_500_000 or len(pcm) % 2:
            raise ValueError("pinned speech fixture is invalid")
        temporary_root = os.environ.get("TMPDIR", "/work")
        with tempfile.TemporaryDirectory(prefix="cloud-journey-source-", dir=temporary_root) as name:
            root = Path(name)
            wav_path, mp3_path = root / "source.wav", root / "source.mp3"
            with wave.open(str(wav_path), "wb") as wav:
                wav.setnchannels(1)
                wav.setsampwidth(2)
                wav.setframerate(16_000)
                wav.writeframes(pcm)
            if wav_path.stat().st_size > len(pcm) + 128:
                raise ValueError("pinned speech fixture exceeded wav bounds")
            digest, byte_count = ffmpeg.transcode_mp3(
                wav_path, media_type="audio/wav", destination=mp3_path,
            )
            encoded = mp3_path.read_bytes()
            if byte_count != len(encoded) or hashlib.sha256(encoded).hexdigest() != digest:
                raise ValueError("pinned MP3 source failed verification")
            return encoded
