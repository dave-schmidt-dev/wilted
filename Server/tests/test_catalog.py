"""Catalog cursor-gap recovery and deletion/update ordering regressions."""

from __future__ import annotations

import copy
import json
import unittest

from Server.authority import handle_request
from Server.authority_snapshot import make_snapshot
from Server.cleanup import revision_object_key
from Server.catalog_store import ensure_catalog_schema, initialize_catalog_scope
from Server.poll import initialize_ledger
from Server.store import ensure_schema
from Server.tests import test_lease
from Server.tests import test_catalog_delivery
from Server.tests.interop_request import SignedTestClient


class CatalogReplayTests(unittest.TestCase):
    def setUp(self) -> None:
        self.delivery = test_catalog_delivery.CatalogDeliveryTests(
            "test_catalog_pages_keep_stable_episode_sequence_separate_from_cursor_and_ranges_are_bound",
        )
        self.delivery.setUp()
        self.addCleanup(self.delivery.doCleanups)

    def test_delta_cursor_gap_requests_a_pinned_snapshot(self) -> None:
        scope = self.delivery.scope

        def prune_history(connection, active_scope, _snapshot):
            ensure_catalog_schema(connection)
            initialize_catalog_scope(connection, active_scope)
            latest = connection.execute(
                "SELECT MAX(event_id) AS value FROM cloud_catalog_events WHERE owner_id=? "
                "AND project_id=? AND feed_id=? AND epoch=?",
                (active_scope["ownerID"], active_scope["projectID"],
                 active_scope["feedID"], active_scope["epoch"]),
            ).fetchone()["value"]
            connection.execute(
                "DELETE FROM cloud_catalog_events WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND event_id<?",
                (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                 active_scope["epoch"], latest),
            )
            return int(latest)

        latest = self.delivery.store.with_active_scope_transaction(scope, prune_history)
        self.assertGreater(latest, 2)
        response = self.delivery._request(
            self.delivery.mac, self.delivery.service, "/v1/catalog",
            self.delivery._catalog_body(scope, after=1),
        )
        value = json.loads(response.body)
        self.assertEqual(response.status, 200)
        self.assertTrue(value["resetRequired"])
        self.assertEqual(value["snapshotSequence"], latest)

    def test_delta_after_floor_minus_one_skips_empty_baseline_sentinel(self) -> None:
        delivery = self.delivery
        scope = delivery.scope
        episode_id = delivery.revision["episodeID"]

        def seed_baseline_and_row(connection, active_scope, _snapshot):
            ensure_catalog_schema(connection)
            initialize_catalog_scope(connection, active_scope)
            identity = (active_scope["ownerID"], active_scope["projectID"],
                        active_scope["feedID"], active_scope["epoch"])
            connection.execute(
                "DELETE FROM cloud_catalog_events WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                identity,
            )
            sentinel = connection.execute(
                "INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind) "
                "VALUES(?,?,?,?,'','baseline')", identity,
            ).lastrowid
            row_event = connection.execute(
                "INSERT INTO cloud_catalog_events(owner_id,project_id,feed_id,epoch,episode_id,event_kind) "
                "VALUES(?,?,?,?,?,'row')", (*identity, episode_id),
            ).lastrowid
            return int(sentinel), int(row_event)

        sentinel, row_event = delivery.store.with_active_scope_transaction(scope, seed_baseline_and_row)
        response = delivery._request(
            delivery.mac, delivery.service, "/v1/catalog",
            delivery._catalog_body(scope, after=sentinel - 1),
        )
        value = delivery._decode(response)
        self.assertEqual(response.status, 200)
        self.assertFalse(value["resetRequired"])
        self.assertEqual(value["changes"][0]["episodeID"], episode_id)
        self.assertEqual(len(value["changes"]), 1)
        self.assertEqual(value["nextCursor"], row_event)

    def test_delete_then_stale_insert_keeps_tombstone_and_denies_media(self) -> None:
        delivery = self.delivery
        scope = delivery.scope
        revision = delivery.revision
        full = delivery._decode(delivery._request(
            delivery.mac, delivery.service, "/v1/catalog", delivery._catalog_body(scope),
        ))
        prior_cursor = full["nextCursor"]

        def delete_then_stale_insert(connection, active_scope, _snapshot):
            ensure_catalog_schema(connection)
            initialize_catalog_scope(connection, active_scope)
            row = connection.execute(
                "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=?",
                (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                 active_scope["epoch"], revision["episodeID"]),
            ).fetchone()
            columns = [entry["name"] for entry in connection.execute("PRAGMA table_info(feed_catalog)")]
            values = tuple(row[column] for column in columns)
            connection.execute(
                "DELETE FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=?",
                (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                 active_scope["epoch"], revision["episodeID"]),
            )
            placeholders = ",".join("?" for _ in columns)
            connection.execute(
                f"INSERT INTO feed_catalog({','.join(columns)}) VALUES({placeholders})", values,
            )

        delivery.store.with_active_scope_transaction(scope, delete_then_stale_insert)
        delta = delivery._decode(delivery._request(
            delivery.mac, delivery.service, "/v1/catalog",
            delivery._catalog_body(scope, after=prior_cursor),
        ))
        change = next(item for item in delta["changes"] if item["episodeID"] == revision["episodeID"])
        self.assertEqual(change["state"], "removed")
        self.assertTrue(change["tombstone"])
        self.assertNotIn("revision", change)

        body = {"scope": scope, **{key: revision[key] for key in (
            "episodeID", "revisionID", "manifestSHA256", "sha256", "byteCount", "generation", "etag",
        )}}
        media = delivery._request(delivery.mac, delivery.service, "/v1/media", body,
                                  byte_range="bytes=0-15", range_header="bytes=0-15")
        self.assertEqual(media.status, 404)
        self.assertEqual(delivery.service._object_reader.bytes_read, 0)


    def test_restore_lifts_prior_epoch_removal_but_not_terminal_completion(self) -> None:
        delivery = self.delivery
        previous_scope = delivery.scope
        previous_revision = delivery.revision
        status = handle_request(delivery.store, {"protocolVersion": 1, "operation": "status",
                                            "scope": previous_scope})
        return_generation = status["state"]["journalGeneration"] + 1
        returning = handle_request(delivery.store, {
            "protocolVersion": 1, "operation": "beginReturn", "scope": previous_scope,
            "journalID": delivery.feed["journal"], "journalGeneration": return_generation,
            "transferID": delivery.feed["transfer"],
        })
        self.assertTrue(returning["accepted"])
        local = handle_request(delivery.store, {
            "protocolVersion": 1, "operation": "finishReturn", "scope": previous_scope,
            "journalID": delivery.feed["journal"], "journalGeneration": return_generation + 1,
            "transferID": delivery.feed["transfer"], "snapshot": returning["snapshot"],
        })
        local_scope = local["state"]["scope"]
        local_snapshot = make_snapshot(local_scope, copy.deepcopy(returning["snapshot"]["records"]))
        local_status = handle_request(delivery.store, {"protocolVersion": 1, "operation": "status",
                                                   "scope": local_scope})
        opt_generation = local_status["state"]["journalGeneration"] + 2
        journal_id, transfer_id = "restore-journal-next", "restore-transfer-next"
        begun = handle_request(delivery.store, {
            "protocolVersion": 1, "operation": "beginOptIn", "scope": local_scope,
            "journalID": journal_id, "journalGeneration": opt_generation,
            "transferID": transfer_id, "snapshot": local_snapshot,
        })
        self.assertTrue(begun["accepted"])
        activated = handle_request(delivery.store, {
            "protocolVersion": 1, "operation": "activateOptIn", "scope": local_scope,
            "journalID": journal_id, "journalGeneration": opt_generation,
            "transferID": transfer_id, "snapshotDigest": local_snapshot["digest"],
            "snapshotCount": local_snapshot["recordCount"],
        })
        scope = activated["state"]["scope"]
        initialize_ledger(delivery.store, scope, delivery.feed["url"], delivery.harness.clock(),
                          subscription_horizon_ms=test_lease.HORIZON)
        revision = delivery._publish_revision(scope, previous_revision["episodeID"])
        phone = SignedTestClient(device_id=delivery.phone.device_id, principal="wilted-ios-app", scope=scope,
                                 issuer=delivery.issuer, private_key=delivery.phone.private_key)
        mac = SignedTestClient(device_id=delivery.mac.device_id, principal="wilted-mac-app", scope=scope,
                               issuer=delivery.issuer, private_key=delivery.mac.private_key)
        service = delivery._service(delivery.store)
        revision_epoch = scope["epoch"] - 2
        tombstone_epoch = scope["epoch"] - 1

        def clone_row(connection, table: str, source, **updates) -> None:
            columns = [item["name"] for item in connection.execute(f"PRAGMA table_info({table})")]
            values = {column: source[column] for column in columns}
            values.update(updates)
            placeholders = ",".join("?" for _ in columns)
            connection.execute(
                f"INSERT OR REPLACE INTO {table}({','.join(columns)}) VALUES({placeholders})",
                tuple(values[column] for column in columns),
            )

        def seed_prior_tombstone(connection, active_scope, _snapshot):
            ensure_schema(connection)
            from Server.catalog_store import ensure_catalog_schema, initialize_catalog_scope

            ensure_catalog_schema(connection)
            initialize_catalog_scope(connection, active_scope)
            key = (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                   active_scope["epoch"], revision["episodeID"])
            current_item = connection.execute(
                "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=?", key,
            ).fetchone()
            current_original = connection.execute(
                "SELECT * FROM feed_originals WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=? ORDER BY intent_id LIMIT 1", key,
            ).fetchone()
            current_revision = connection.execute(
                "SELECT * FROM feed_revisions WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=? AND revision_id=?", (*key, revision["revisionID"]),
            ).fetchone()
            current_state = connection.execute(
                "SELECT * FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                key[:4],
            ).fetchone()
            prior_key = revision_object_key(dict(active_scope, epoch=revision_epoch), revision["revisionID"])
            clone_row(connection, "feed_state", current_state, epoch=revision_epoch)
            clone_row(connection, "feed_state", current_state, epoch=tombstone_epoch)
            clone_row(connection, "feed_originals", current_original, epoch=revision_epoch,
                      object_key=f"original-prior-{revision_epoch}-{revision['episodeID']}")
            clone_row(connection, "feed_revisions", current_revision, epoch=revision_epoch,
                      object_key=prior_key)
            clone_row(connection, "feed_catalog", current_item, epoch=revision_epoch,
                      lifecycle="ready", prepared_revision_id=revision["revisionID"])
            clone_row(connection, "feed_catalog", current_item, epoch=tombstone_epoch,
                      lifecycle="retired", prepared_revision_id=revision["revisionID"])
            connection.execute(
                "DELETE FROM feed_revisions WHERE owner_id=? AND project_id=? AND feed_id=? "
                "AND epoch=? AND episode_id=? AND revision_id=?",
                (*key, revision["revisionID"]),
            )

        delivery.store.with_active_scope_transaction(scope, seed_prior_tombstone)
        before = delivery._decode(delivery._request(mac, service, "/v1/catalog", delivery._catalog_body(scope)))
        before_row = next(row for row in before["episodes"] if row["episodeID"] == revision["episodeID"])
        self.assertEqual(before_row["state"], "removed")

        unavailable = {"scope": scope, "operationID": "restore-unavailable-revision",
                       "episodeID": revision["episodeID"], "revisionID": "rev-" + "f" * 64,
                       "kind": "restore", "expectedEpoch": scope["epoch"]}
        rejected = delivery._decode(delivery._request(phone, service, "/v1/intents", unavailable))
        self.assertEqual(rejected["receipt"]["resultCode"], "revision_unavailable")
        unavailable_same_revision = {**unavailable, "operationID": "restore-unavailable-origin-epoch",
                                     "revisionID": revision["revisionID"],
                                     "expectedEpoch": revision_epoch - 1}
        rejected_same_revision = delivery._decode(delivery._request(
            phone, service, "/v1/intents", unavailable_same_revision,
        ))
        self.assertEqual(rejected_same_revision["receipt"]["resultCode"], "revision_unavailable")
        still_removed = delivery._decode(delivery._request(
            mac, service, "/v1/catalog", delivery._catalog_body(scope, after=before["nextCursor"]),
        ))
        still_removed_row = next(change for change in still_removed["changes"]
                                 if change["episodeID"] == revision["episodeID"])
        self.assertEqual(still_removed_row["state"], "removed")

        restore = {"scope": scope, "operationID": "restore-prior-epoch-removal",
                   "episodeID": revision["episodeID"], "revisionID": revision["revisionID"],
                   "kind": "restore", "expectedEpoch": scope["epoch"]}
        accepted = delivery._decode(delivery._request(phone, service, "/v1/intents", restore))
        self.assertEqual(accepted["receipt"]["resultCode"], "accepted")
        restored = delivery._decode(delivery._request(
            mac, service, "/v1/catalog",
            delivery._catalog_body(scope, after=still_removed["nextCursor"]),
        ))
        restored_row = next(change for change in restored["changes"]
                            if change["episodeID"] == revision["episodeID"])
        self.assertEqual(restored_row["state"], "ready")
        self.assertEqual(restored_row["revision"]["revisionID"], revision["revisionID"])

        def mark_completed(connection, active_scope, _snapshot):
            connection.execute(
                "UPDATE feed_catalog SET lifecycle='completed' WHERE owner_id=? AND project_id=? "
                "AND feed_id=? AND epoch=? AND episode_id=?",
                (active_scope["ownerID"], active_scope["projectID"], active_scope["feedID"],
                 tombstone_epoch, revision["episodeID"]),
            )

        delivery.store.with_active_scope_transaction(scope, mark_completed)
        terminal_restore = {**restore, "operationID": "restore-terminal-completion"}
        denied = delivery._decode(delivery._request(phone, service, "/v1/intents", terminal_restore))
        self.assertEqual(denied["receipt"]["resultCode"], "already_completed")
        terminal_delta = delivery._decode(delivery._request(
            mac, service, "/v1/catalog",
            delivery._catalog_body(scope, after=restored["nextCursor"]),
        ))
        terminal_row = next(change for change in terminal_delta["changes"]
                            if change["episodeID"] == revision["episodeID"])
        self.assertEqual(terminal_row["state"], "completed")
        self.assertTrue(terminal_row["tombstone"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
