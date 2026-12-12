"""Offline API coverage for catalog paging, verified ranges, and listener intents."""

from __future__ import annotations

import copy
import hashlib
import io
import json
import tempfile
import unittest
from pathlib import Path

from Server.api import APIService
from Server.authority import handle_request
from Server.authority_snapshot import make_snapshot
from Server.authority_store import SQLiteAuthorityStore
from Server.cleanup import revision_object_key
from Server.identity import derive_podcast_revision
from Server.manifest import canonical_manifest
from Server.media import LocalObjectRangeReader
from Server.objects import LocalSyntheticObjectStore
from Server.poll import initialize_ledger
from Server.runtime import ENGINE_VERSION
from Server.store import ensure_schema
from Server.tests import test_lease
from Server.tests.interop_request import SignedTestClient, service_verifier
from Server.tests import test_manifest


class CatalogDeliveryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.harness = test_lease.LeaseTests()
        self.harness.setUp()
        self.addCleanup(self.harness.tearDown)
        self.feed = self.harness.feeds["one"]
        self.store = self.harness.store
        self.scope = self.feed["scope"]
        self.episode_id = self.feed["episodes"][0].episode_id
        self.fixture_episode_id = self.feed["episodes"][1].episode_id
        self.issuer = test_lease.SyntheticIssuer()
        self.mac = self._client("mac-fixture-owner", "wilted-mac-app", "mac-owner")
        self.phone = self._client("ios-fixture-listener", "wilted-ios-app", "ios-listener")
        self.object_root = self.harness.root / "catalog-delivery-media"
        self.objects = LocalSyntheticObjectStore(self.object_root)
        self.revision = self._publish_revision(self.scope, self.episode_id)
        self.service = self._service(self.store)

    def _client(self, device_id: str, principal: str, role: str) -> SignedTestClient:
        client = SignedTestClient(device_id=device_id, principal=principal,
                                  scope=self.scope, issuer=self.issuer)
        self.store.provision_synthetic_device(device_id=device_id, owner_id=self.scope["ownerID"],
                                              project_id=self.scope["projectID"],
                                              public_key=client.public_key, role=role)
        return client

    def _service(self, store: SQLiteAuthorityStore, *, allow_fixture_provider: bool = False) -> APIService:
        return APIService(store, service_verifier(self.issuer), project_id=self.scope["projectID"],
                          object_reader=LocalObjectRangeReader(self.object_root),
                          allow_fixture_provider=allow_fixture_provider)

    @staticmethod
    def _decode(response) -> dict:
        return json.loads(response.body.decode("utf-8"))

    def _request(self, client: SignedTestClient, service: APIService, path: str, body: dict,
                 *, byte_range: str = "-", range_header: str | None = None):
        headers = () if range_header is None else (("range", range_header),)
        return service.handle(client.request(path=path, body=body, byte_range=byte_range,
                                             extra_headers=headers))

    def _publish_revision(self, scope: dict, episode_id: str, *, fixture_provider: bool = False,
                          media_variant: bytes = b"") -> dict:
        manifest_test = test_manifest.ManifestValidationTests()
        manifest_test.setUp()
        manifest = copy.deepcopy(manifest_test.cut_value() if fixture_provider else manifest_test.value)
        audio_bytes = b"synthetic-mpeg-frame-" * 12 + media_variant
        audio_sha = hashlib.sha256(audio_bytes).hexdigest()
        source_bytes = b"synthetic-original-source"
        source_sha = "sha256:" + hashlib.sha256(source_bytes).hexdigest()
        audio_duration = manifest["audio"]["durationSeconds"]
        audio = {"sha256": audio_sha, "byteCount": len(audio_bytes),
                 "mediaType": "audio/mpeg", "durationSeconds": audio_duration}
        source = {"sha256": source_sha, "byteCount": len(source_bytes), "etag": "source-etag"}

        def seed(connection, active_scope, snapshot):
            ensure_schema(connection)
            row = connection.execute(
                "SELECT intent_id,policy_version FROM feed_catalog WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=?",
                (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                 active_scope["epoch"], episode_id),
            ).fetchone()
            if row is None:
                raise AssertionError("synthetic feed row is missing")
            intent_id = row["intent_id"] or "intent-delivery-fixture"
            policy_version = row["policy_version"]
            revision_id = derive_podcast_revision(episode_id, "sha256:" + audio_sha)
            manifest.update({"episodeID": episode_id, "revisionID": revision_id,
                             "policyVersion": policy_version, "source": source, "audio": audio})
            manifest["provenance"]["policyVersion"] = policy_version
            encoded = canonical_manifest(manifest)
            manifest_digest = hashlib.sha256(encoded).hexdigest()
            key = revision_object_key(active_scope, revision_id)
            now_ms = int(self.harness.clock().timestamp() * 1000)
            connection.execute(
                "INSERT INTO feed_originals(owner_id,project_id,feed_id,epoch,episode_id,intent_id,object_key,"
                "generation,content_hash,byte_count,etag,content_type) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                 active_scope["epoch"], episode_id, intent_id,
                 "original-delivery-fixture-" + episode_id, 0,
                 source_sha, len(source_bytes), "source-etag", "audio/mpeg"),
            )
            connection.execute(
                "INSERT INTO feed_revisions(owner_id,project_id,feed_id,epoch,episode_id,intent_id,policy_version,"
                "revision_id,object_key,generation,content_hash,byte_count,pipeline_revision,source_hash,published_at_ms,"
                "manifest_json,manifest_sha256,duration_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                 active_scope["epoch"], episode_id, intent_id, policy_version, revision_id, key, 0,
                 "sha256:" + audio_sha, len(audio_bytes), ENGINE_VERSION, source_sha, now_ms,
                 encoded.decode("utf-8"), manifest_digest, round(audio_duration * 1000)),
            )
            connection.execute(
                "UPDATE feed_catalog SET intent_id=?,prepared_revision_id=?,lifecycle='ready' "
                "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (intent_id, revision_id, active_scope["ownerID"], active_scope["projectID"],
                 active_scope["feedID"], active_scope["epoch"], episode_id),
            )
            records = copy.deepcopy(snapshot["records"])
            episode = next(record["episode"] for record in records
                           if record["kind"] == "episode" and record["id"] == episode_id)
            episode["preparedRevisionID"] = revision_id
            replacement = make_snapshot(active_scope, records)
            self.store.replace_active_snapshot(connection, active_scope, snapshot["digest"], replacement)
            return {"episodeID": episode_id, "revisionID": revision_id, "manifestSHA256": manifest_digest,
                    "sha256": audio_sha, "byteCount": len(audio_bytes), "generation": 0,
                    "etag": f'"sha256-{audio_sha}-0"', "policyDigest": policy_version,
                    "preparedAtMilliseconds": now_ms, "intentID": intent_id, "chapters": manifest["chapters"],
                    "audio": audio_bytes, "objectKey": key}

        result = self.store.with_active_scope_transaction(scope, seed)
        self.objects.put_generation_zero(result["objectKey"], io.BytesIO(result["audio"]))
        result.pop("audio")
        return result

    def _catalog_body(self, scope: dict, *, after: int = 0, size: int = 50,
                      snapshot: int | None = None, after_id: str | None = None) -> dict:
        return {"scope": scope, "afterSequence": after, "pageSize": size,
                "snapshotSequence": snapshot, "afterEpisodeID": after_id}

    def test_catalog_pages_keep_stable_episode_sequence_separate_from_cursor_and_ranges_are_bound(self) -> None:
        second_revision = self._publish_revision(self.scope, self.fixture_episode_id)
        rows = []
        body = self._catalog_body(self.scope, size=1)
        first = self._decode(self._request(self.mac, self.service, "/v1/catalog", body))
        self.assertTrue(first["resetRequired"])
        self.assertFalse(first["complete"])
        rows.extend(first["episodes"])
        snapshot_sequence = first["snapshotSequence"]
        after_id = first["nextEpisodeID"]
        while after_id is not None:
            page = self._decode(self._request(
                self.mac, self.service, "/v1/catalog",
                self._catalog_body(self.scope, size=1, snapshot=snapshot_sequence, after_id=after_id),
            ))
            rows.extend(page["episodes"])
            after_id = page["nextEpisodeID"]
            if page["complete"]:
                cursor = page["nextCursor"]
                break
        identities = [row["episodeID"] for row in rows]
        self.assertEqual(identities, sorted(set(identities)))
        row = next(value for value in rows if value["episodeID"] == self.revision["episodeID"])
        self.assertEqual(row["state"], "ready")
        self.assertEqual(row["revision"]["revisionID"], self.revision["revisionID"])
        self.assertEqual(row["revision"]["intentID"], self.revision["intentID"])
        self.assertEqual(row["revision"]["policyDigest"], self.revision["policyDigest"])
        self.assertEqual(row["revision"]["preparedAtMilliseconds"], self.revision["preparedAtMilliseconds"])
        self.assertEqual(row["revision"]["chapters"], self.revision["chapters"])

        media_body = {"scope": self.scope, **{key: self.revision[key] for key in (
            "episodeID", "revisionID", "manifestSHA256", "sha256", "byteCount", "generation", "etag",
        )}}
        ranged = self._request(self.mac, self.service, "/v1/media", media_body,
                               byte_range="bytes=0-15", range_header="bytes=0-15")
        self.assertEqual(ranged.status, 206)
        self.assertEqual(len(ranged.body), 16)
        headers = dict(ranged.headers)
        self.assertEqual(headers["content-range"], f"bytes 0-15/{self.revision['byteCount']}")
        self.assertEqual(headers["etag"], self.revision["etag"])
        self.assertEqual(headers["x-wilted-revision-id"], self.revision["revisionID"])
        mismatched = self._request(self.mac, self.service, "/v1/media", media_body,
                                   byte_range="bytes=16-31", range_header="bytes=0-15")
        self.assertEqual(mismatched.status, 401)

        remove = {"scope": self.scope, "operationID": "remove-second", "episodeID": second_revision["episodeID"],
                  "revisionID": second_revision["revisionID"], "kind": "removed",
                  "expectedEpoch": self.scope["epoch"]}
        removed_receipt = self._decode(self._request(self.phone, self.service, "/v1/intents", remove))
        self.assertEqual(removed_receipt["receipt"]["resultCode"], "accepted")
        removed_delta = self._decode(self._request(
            self.mac, self.service, "/v1/catalog", self._catalog_body(self.scope, after=cursor),
        ))
        removed_row = next(change for change in removed_delta["changes"]
                           if change["episodeID"] == second_revision["episodeID"])
        self.assertEqual(removed_row["state"], "removed")
        self.assertTrue(removed_row["tombstone"])

        restore = {**remove, "operationID": "restore-second", "kind": "restore"}
        restored_receipt = self._decode(self._request(self.phone, self.service, "/v1/intents", restore))
        self.assertEqual(restored_receipt["receipt"]["resultCode"], "accepted")
        restored_delta = self._decode(self._request(
            self.mac, self.service, "/v1/catalog",
            self._catalog_body(self.scope, after=removed_delta["nextCursor"]),
        ))
        restored_row = next(change for change in restored_delta["changes"]
                            if change["episodeID"] == second_revision["episodeID"])
        self.assertEqual(restored_row["state"], "ready")
        self.assertFalse(restored_row["tombstone"])

        operation = {"scope": self.scope, "operationID": "complete-first", "episodeID": row["episodeID"],
                     "revisionID": self.revision["revisionID"], "kind": "completed",
                     "expectedEpoch": self.scope["epoch"]}
        accepted = self._decode(self._request(self.phone, self.service, "/v1/intents", operation))
        self.assertEqual(accepted["receipt"]["resultCode"], "accepted")
        replay = self._decode(self._request(self.phone, self.service, "/v1/intents", operation))
        self.assertEqual(replay, accepted)
        receipts = self._decode(self._request(
            self.phone, self.service, "/v1/receipts",
            {"scope": self.scope, "afterSequence": 0, "pageSize": 50},
        ))
        accepted_receipt = next(receipt for receipt in receipts["receipts"]
                                if receipt["operationID"] == operation["operationID"])
        self.assertEqual(accepted_receipt, accepted["receipt"])
        self.assertEqual(accepted["receipt"]["serverSequence"], receipts["nextCursor"])

        for operation_id, kind in (("remove-after-complete", "removed"),
                                   ("restore-after-complete", "restore")):
            dominant = {**operation, "operationID": operation_id, "kind": kind}
            reply = self._decode(self._request(self.phone, self.service, "/v1/intents", dominant))
            self.assertEqual(reply["receipt"]["resultCode"], "already_completed")

        delta = self._decode(self._request(
            self.mac, self.service, "/v1/catalog",
            self._catalog_body(self.scope, after=restored_delta["nextCursor"]),
        ))
        completed = next(change for change in delta["changes"] if change["episodeID"] == row["episodeID"])
        self.assertEqual(completed["state"], "completed")
        self.assertTrue(completed["tombstone"])
        self.assertEqual(completed["serverSequence"], row["serverSequence"])
        self.assertGreater(delta["nextCursor"], cursor)

    def test_fixture_label_provider_requires_explicit_service_opt_in(self) -> None:
        revision = self._publish_revision(self.scope, self.fixture_episode_id, fixture_provider=True)
        default_page = self._decode(self._request(
            self.mac, self.service, "/v1/catalog", self._catalog_body(self.scope),
        ))
        default_row = next(row for row in default_page["episodes"]
                           if row["episodeID"] == self.fixture_episode_id)
        self.assertNotIn("revision", default_row)
        opted_in = self._service(self.store, allow_fixture_provider=True)
        opted_page = self._decode(self._request(
            self.mac, opted_in, "/v1/catalog", self._catalog_body(self.scope),
        ))
        opted_row = next(row for row in opted_page["episodes"]
                         if row["episodeID"] == self.fixture_episode_id)
        self.assertEqual(opted_row["revision"]["revisionID"], revision["revisionID"])

    def test_late_intent_replays_through_handback_and_cannot_retire_replacement_revision(self) -> None:
        old_scope = self.scope
        old_revision = self.revision
        status = handle_request(self.store, {"protocolVersion": 1, "operation": "status", "scope": old_scope})
        begin_generation = status["state"]["journalGeneration"] + 1
        returning = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginReturn", "scope": old_scope,
            "journalID": self.feed["journal"], "journalGeneration": begin_generation,
            "transferID": self.feed["transfer"],
        })
        self.assertTrue(returning["accepted"])
        local = handle_request(self.store, {
            "protocolVersion": 1, "operation": "finishReturn", "scope": old_scope,
            "journalID": self.feed["journal"], "journalGeneration": begin_generation + 1,
            "transferID": self.feed["transfer"], "snapshot": returning["snapshot"],
        })
        successor = local["state"]["scope"]
        self.assertEqual(successor["epoch"], old_scope["epoch"] + 1)
        successor_client = SignedTestClient(device_id=self.phone.device_id, principal="wilted-ios-app",
                                            scope=successor, issuer=self.issuer,
                                            private_key=self.phone.private_key)
        successor_service = self._service(self.store)

        late = {"scope": successor, "operationID": "late-complete-old-revision",
                "episodeID": old_revision["episodeID"], "revisionID": old_revision["revisionID"],
                "kind": "completed", "expectedEpoch": old_scope["epoch"]}
        queued = self._decode(self._request(successor_client, successor_service, "/v1/intents", late))
        self.assertEqual(queued["receipt"]["resultCode"], "queued")
        self.assertEqual(queued["receipt"]["expectedEpoch"], old_scope["epoch"])
        self.assertEqual(queued["receipt"]["acceptedEpoch"], successor["epoch"])

        original_scope_client = self.phone
        replay = self._decode(self._request(original_scope_client, successor_service, "/v1/intents", {
            **late, "scope": old_scope,
        }))
        self.assertEqual(replay, queued)
        local_receipts = self._decode(self._request(
            successor_client, successor_service, "/v1/receipts",
            {"scope": successor, "afterSequence": 0, "pageSize": 50},
        ))
        self.assertEqual(local_receipts["receipts"], [queued["receipt"]])

        old_snapshot = copy.deepcopy(returning["snapshot"])
        replacement_bytes = b"synthetic-mpeg-frame-" * 12 + b"replacement"
        new_revision_id = derive_podcast_revision(
            old_revision["episodeID"], "sha256:" + hashlib.sha256(replacement_bytes).hexdigest(),
        )
        for record in old_snapshot["records"]:
            if record["kind"] == "episode" and record["id"] == old_revision["episodeID"]:
                record["episode"]["preparedRevisionID"] = new_revision_id
        successor_snapshot = make_snapshot(successor, old_snapshot["records"])
        next_status = handle_request(self.store, {
            "protocolVersion": 1, "operation": "status", "scope": successor,
        })
        opt_in_generation = next_status["state"]["journalGeneration"] + 2
        new_journal, new_transfer = "journal-next", "transfer-next"
        begun = handle_request(self.store, {
            "protocolVersion": 1, "operation": "beginOptIn", "scope": successor,
            "journalID": new_journal, "journalGeneration": opt_in_generation,
            "transferID": new_transfer, "snapshot": successor_snapshot,
        })
        self.assertTrue(begun["accepted"])
        activated = handle_request(self.store, {
            "protocolVersion": 1, "operation": "activateOptIn", "scope": successor,
            "journalID": new_journal, "journalGeneration": opt_in_generation,
            "transferID": new_transfer, "snapshotDigest": successor_snapshot["digest"],
            "snapshotCount": successor_snapshot["recordCount"],
        })
        current_scope = activated["state"]["scope"]
        initialize_ledger(self.store, current_scope, self.feed["url"], self.harness.clock(),
                          subscription_horizon_ms=test_lease.HORIZON)
        replacement = self._publish_revision(current_scope, old_revision["episodeID"],
                                             media_variant=b"replacement")
        current_client = SignedTestClient(device_id=self.phone.device_id, principal="wilted-ios-app",
                                          scope=current_scope, issuer=self.issuer,
                                          private_key=self.phone.private_key)
        current_service = self._service(self.store)
        receipts = self._decode(self._request(
            current_client, current_service, "/v1/receipts",
            {"scope": current_scope, "afterSequence": 0, "pageSize": 50},
        ))
        self.assertEqual(receipts["receipts"][0], queued["receipt"])
        self.assertEqual(receipts["receipts"][0]["serverSequence"], receipts["nextCursor"])

        page = self._decode(self._request(
            current_client, current_service, "/v1/catalog", self._catalog_body(current_scope),
        ))
        row = next(item for item in page["episodes"] if item["episodeID"] == replacement["episodeID"])
        self.assertEqual(row["state"], "ready")
        self.assertEqual(row["revision"]["revisionID"], replacement["revisionID"])
        self.assertNotEqual(row["revision"]["revisionID"], old_revision["revisionID"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
