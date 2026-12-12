"""Atomic poll application for one registered podcast feed."""

from __future__ import annotations

import hashlib
import json
import sqlite3
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Callable
from urllib.parse import urlsplit

from Server.authority_snapshot import digest, make_snapshot
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.duplicates import EpisodeEvidence, matches_fingerprint_evidence
from Server.feed_policy import PolicyRejected, admission_order, evaluate_rules
from Server.feed_xml import FeedEpisode, FeedRejected, ParsedFeed
from Server.queue import active_capacity, enqueue_automatic, promote_waiting
from Server.store import (FeedStoreError, active_records, ensure_schema, json_text,
                          policy_version, read_rules, require_consent_baseline, scope_key)


MAX_SCHEDULER_ITEMS = 1_000
MAX_RULE_EVALUATIONS_PER_POLL = 100
FEED_PARSER_CACHE_VERSION = 1


@dataclass(frozen=True, slots=True)
class PollApplyResult:
    """Persisted result with only bounded counts and content-free status."""

    changed: bool
    duplicate_etag: bool
    item_count: int
    admitted_count: int
    cursor_sequence: int
    snapshot_digest: str


def _timestamp(value: datetime) -> int:
    if value.tzinfo is None or value.utcoffset() is None:
        raise FeedStoreError("naive_clock")
    return int(value.astimezone(timezone.utc).timestamp() * 1000)


def content_key(body_sha256: str) -> str:
    """Return the identity of bytes actually received, independent of ETag."""
    if (not isinstance(body_sha256, str) or len(body_sha256) != 64
            or any(character not in "0123456789abcdef" for character in body_sha256)):
        raise FeedStoreError("invalid_body_digest")
    return "sha256:" + body_sha256


def validation_key(body_sha256: str, *, feed_url: str,
                   allowed_enclosure_origins: frozenset[str]) -> str:
    """Bind a body digest to the parser revision and trusted asset allowlist."""
    content_key(body_sha256)
    context = {"body": body_sha256, "feedURL": feed_url,
               "assetOrigins": sorted(allowed_enclosure_origins),
               "parserVersion": FEED_PARSER_CACHE_VERSION}
    return "sha256:" + hashlib.sha256(json_text(context).encode("utf-8")).hexdigest()


def _ensure_receipt_validation_columns(connection: sqlite3.Connection) -> None:
    columns = {row["name"] for row in connection.execute("PRAGMA table_info(feed_poll_receipts)")}
    for name, declaration in (("item_count", "INTEGER"), ("validation_key", "TEXT"),
                              ("policy_version", "TEXT")):
        if name not in columns:
            connection.execute(f"ALTER TABLE feed_poll_receipts ADD COLUMN {name} {declaration}")


def _save_validation(connection: sqlite3.Connection, scope: dict, *, body_key: str,
                     checked_key: str, version: str, item_count: int, cursor_sequence: int,
                     snapshot_digest: str, admitted_count: int, now_ms: int) -> None:
    _ensure_receipt_validation_columns(connection)
    connection.execute(
        "INSERT INTO feed_poll_receipts(owner_id,project_id,feed_id,epoch,etag,cursor_sequence,snapshot_digest,admitted_count,created_at_ms,item_count,validation_key,policy_version) "
        "VALUES(?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(owner_id,project_id,feed_id,epoch,etag) DO UPDATE SET "
        "cursor_sequence=excluded.cursor_sequence,snapshot_digest=excluded.snapshot_digest,"
        "admitted_count=excluded.admitted_count,created_at_ms=excluded.created_at_ms,"
        "item_count=excluded.item_count,validation_key=excluded.validation_key,policy_version=excluded.policy_version",
        (*scope_key(scope), body_key, cursor_sequence, snapshot_digest, admitted_count,
         now_ms, item_count, checked_key, version),
    )


def _complete_poll_event(connection: sqlite3.Connection, scope: dict, now_ms: int) -> None:
    connection.execute(
        "INSERT INTO feed_work_events(owner_id,project_id,feed_id,epoch,episode_id,intent_id,state,progress_units,progress_total,message,created_at_ms) "
        "VALUES(?,?,?,?,'','', 'complete',1,1,'feed_received',?)",
        (*scope_key(scope), now_ms),
    )


def reuse_validated_feed(store: SQLiteAuthorityStore, scope: dict, *, body_key: str,
                         checked_key: str, expected_snapshot_digest: str,
                         now: datetime, before_commit: Callable[[], None] | None = None) -> PollApplyResult | None:
    """Commit an exact, previously validated repeat without reparsing XML."""
    now_ms = _timestamp(now)

    def apply_cached(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
        ensure_schema(connection)
        _ensure_receipt_validation_columns(connection)
        state = connection.execute(
            "SELECT * FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
            scope_key(current_scope),
        ).fetchone()
        if state is None:
            raise FeedStoreError("feed_ledger_not_initialized")
        if state["polling_stopped"]:
            raise FeedStoreError("polling_stopped")
        if snapshot["digest"] != expected_snapshot_digest:
            raise AuthorityRejected("snapshot_conflict")
        current_version = policy_version(connection, current_scope, snapshot)
        if state["policy_version"] != current_version:
            raise FeedStoreError("policy_version_changed")
        validated = connection.execute(
            "SELECT * FROM feed_poll_receipts WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND etag=?",
            (*scope_key(current_scope), body_key),
        ).fetchone()
        if (validated is None or not state["initial_sync_complete"]
                or state["applied_policy_version"] != current_version
                or state["etag"] != body_key
                or validated["validation_key"] != checked_key
                or validated["policy_version"] != current_version
                or validated["item_count"] is None):
            return None

        if before_commit is not None:
            before_commit()
        policy = next(record["policy"] for record in snapshot["records"] if record["kind"] == "policy")
        updated, promoted = promote_waiting(
            store, connection, current_scope, snapshot, policy, current_version, now_ms)
        connection.execute(
            "UPDATE feed_state SET last_poll_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
            (now_ms, *scope_key(current_scope)),
        )
        _complete_poll_event(connection, current_scope, now_ms)
        return PollApplyResult(updated["digest"] != snapshot["digest"] or promoted > 0, True,
                               validated["item_count"], promoted, state["cursor_sequence"],
                               updated["digest"])

    return store.with_active_scope_transaction(scope, apply_cached)


def _episode_record(episode: dict) -> dict:
    value = {"episodeID": episode["episodeID"], "fingerprint": episode["fingerprint"],
             "eligibility": episode["eligibility"], "decision": episode["decision"],
             "duplicateState": episode["duplicateState"], "duplicateMembers": episode["duplicateMembers"]}
    for field in ("publishedAtMilliseconds", "durationMilliseconds", "byteCount", "preparedRevisionID"):
        if field in episode and episode[field] is not None:
            value[field] = episode[field]
    return {"id": episode["episodeID"], "kind": "episode", "episode": value}


def _snapshot_episode(records: list[dict], episode_id: str) -> dict | None:
    for record in records:
        if record["kind"] == "episode" and record["id"] == episode_id:
            return record["episode"]
    return None


def _set_snapshot_episode(records: list[dict], episode: dict) -> None:
    record = _episode_record(episode)
    for index, previous in enumerate(records):
        if previous["kind"] == "episode" and previous["id"] == record["id"]:
            records[index] = record
            return
    records.append(record)


def _duplicate_holds(connection: sqlite3.Connection, scope: dict,
                     episodes: tuple[FeedEpisode, ...], existing_ids: set[str]) -> dict[str, set[str]]:
    """Index old metadata, corrected copies, then prior newcomers in publisher order."""
    buckets: dict[str, list[EpisodeEvidence]] = {}

    def add(item_id: str, title: str, fingerprint: str, published_ms: int | None,
            duration_ms: int | None, byte_count: int | None) -> None:
        if not fingerprint:
            return
        evidence = EpisodeEvidence(scope["feedID"], item_id, title, published_ms, duration_ms, byte_count)
        buckets.setdefault(fingerprint, []).append(evidence)

    rows = connection.execute(
        "SELECT episode_id,title,fingerprint,published_ms,duration_ms,byte_count FROM feed_catalog "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
        scope_key(scope),
    ).fetchall()
    for row in rows:
        existing_ids.add(row["episode_id"])
        add(row["episode_id"], row["title"], row["fingerprint"], row["published_ms"],
            row["duration_ms"], row["byte_count"])

    incoming_by_id = {item.episode_id: item for item in episodes}
    for item_id in existing_ids:
        item = incoming_by_id.get(item_id)
        if item is not None:
            add(item.episode_id, item.title, item.fingerprint, item.published_at_ms,
                item.duration_ms, item.byte_count)

    holds: dict[str, set[str]] = {}
    for item in episodes:
        candidate = EpisodeEvidence(scope["feedID"], item.episode_id, item.title,
                                    item.published_at_ms, item.duration_ms, item.byte_count)
        if item.episode_id not in existing_ids:
            matches = {
                earlier.episode_id for earlier in buckets.get(item.fingerprint, ())
                if matches_fingerprint_evidence(candidate, item.fingerprint, earlier, item.fingerprint)
            }
            if matches:
                holds[item.episode_id] = matches
            add(item.episode_id, item.title, item.fingerprint, item.published_at_ms,
                item.duration_ms, item.byte_count)
    return holds


def _insert_catalog(connection: sqlite3.Connection, scope: dict, episode: dict) -> None:
    connection.execute(
        "INSERT INTO feed_catalog(owner_id,project_id,feed_id,epoch,episode_id,title,notes,guid,enclosure_url,published_ms,duration_ms,byte_count,fingerprint,eligibility,decision,decision_source,duplicate_state,duplicate_members,lifecycle,policy_version,intent_id,prepared_revision_id,sequence) "
        "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) "
        "ON CONFLICT(owner_id,project_id,feed_id,epoch,episode_id) DO UPDATE SET "
        "title=excluded.title,notes=excluded.notes,guid=excluded.guid,enclosure_url=excluded.enclosure_url,"
        "published_ms=excluded.published_ms,duration_ms=excluded.duration_ms,byte_count=excluded.byte_count,"
        "fingerprint=excluded.fingerprint,eligibility=excluded.eligibility,decision=excluded.decision,"
        "decision_source=excluded.decision_source,duplicate_state=excluded.duplicate_state,"
        "duplicate_members=excluded.duplicate_members,lifecycle=excluded.lifecycle,"
        "policy_version=excluded.policy_version,intent_id=COALESCE(excluded.intent_id,feed_catalog.intent_id),"
        "prepared_revision_id=COALESCE(feed_catalog.prepared_revision_id,excluded.prepared_revision_id),"
        "sequence=MIN(feed_catalog.sequence,excluded.sequence)",
        (*scope_key(scope), episode["episodeID"], episode["title"], episode["notes"], episode["guid"],
         episode["enclosureURL"], episode["publishedAtMilliseconds"], episode["durationMilliseconds"],
         episode["byteCount"], episode["fingerprint"], episode["eligibility"], episode["decision"],
         episode["decisionSource"], episode["duplicateState"], json_text(episode["duplicateMembers"]),
         episode["lifecycle"], episode["policyVersion"], episode.get("intentID"),
         episode.get("preparedRevisionID"), episode["sequence"]),
    )


def initialize_ledger(store: SQLiteAuthorityStore, scope: dict, canonical_url: str,
                      now: datetime, *, subscription_horizon_ms: int | None = None) -> tuple[dict, bool, str]:
    """Create a local feed ledger only from the active, complete handover snapshot."""
    now_ms = _timestamp(now)
    if (subscription_horizon_ms is not None
            and (type(subscription_horizon_ms) is not int or not 0 <= subscription_horizon_ms < 2**63)):
        raise FeedStoreError("invalid_subscription_horizon")

    def initialize(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
        ensure_schema(connection)
        baseline = require_consent_baseline(snapshot)
        version = policy_version(connection, current_scope, snapshot)
        state = connection.execute(
            "SELECT * FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
            scope_key(current_scope),
        ).fetchone()
        if state is None:
            cursor = next(record["cursor"] for record in snapshot["records"] if record["kind"] == "cursor")
            connection.execute(
                "INSERT INTO feed_state(owner_id,project_id,feed_id,producer_id,epoch,canonical_url,etag,cursor_sequence,initial_sync_complete,policy_version,last_poll_ms,polling_stopped,logical_now_ms,applied_policy_version,subscription_horizon_ms) "
                "VALUES(?,?,?,?,?,?,NULL,?,0,?,NULL,0,?,?,?)",
                (*scope_key(current_scope)[:3], current_scope["producerID"], current_scope["epoch"],
                 canonical_url, cursor["sequence"], version, now_ms, version, subscription_horizon_ms),
            )
            for record in snapshot["records"]:
                if record["kind"] != "episode":
                    continue
                item = record["episode"]
                connection.execute(
                    "INSERT INTO feed_baseline(owner_id,project_id,feed_id,epoch,episode_id,fingerprint,published_ms,duration_ms,byte_count,duplicate_state,duplicate_members) "
                    "VALUES(?,?,?,?,?,?,?,?,?,?,?)",
                    (*scope_key(current_scope), record["id"], item["fingerprint"],
                     item.get("publishedAtMilliseconds"), item.get("durationMilliseconds"), item.get("byteCount"),
                     item["duplicateState"], json_text(item["duplicateMembers"])),
                )
                # Handover rows intentionally have no title or playback history.
                _insert_catalog(connection, current_scope, {
                    "episodeID": record["id"], "title": "", "notes": "", "guid": None,
                    "enclosureURL": "", "publishedAtMilliseconds": item.get("publishedAtMilliseconds"),
                    "durationMilliseconds": item.get("durationMilliseconds"), "byteCount": item.get("byteCount"),
                    "fingerprint": item["fingerprint"], "eligibility": item["eligibility"],
                    "decision": item["decision"], "decisionSource": "baseline",
                    "duplicateState": item["duplicateState"], "duplicateMembers": item["duplicateMembers"],
                    "lifecycle": "retired" if item["eligibility"] == "excluded" else "present",
                    "policyVersion": version, "intentID": None,
                    "preparedRevisionID": item.get("preparedRevisionID"),
                    "sequence": item.get("publishedAtMilliseconds") or 2**63 - 1,
                })
            state = connection.execute(
                "SELECT * FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                scope_key(current_scope),
            ).fetchone()
        elif (state["canonical_url"] != canonical_url
              or (subscription_horizon_ms is not None
                  and state["subscription_horizon_ms"] != subscription_horizon_ms)):
            raise FeedStoreError("feed_configuration_changed")
        if state["policy_version"] != version:
            # A policy change fences automatic queue work; manual choices and
            # intents remain durable and are never overwritten by a stale plan.
            connection.execute(
                "UPDATE feed_leases SET status='fenced',updated_at_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND status='leased'",
                (now_ms, *scope_key(current_scope)),
            )
            connection.execute(
                "UPDATE feed_intents SET state='superseded' WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
                "AND intent_kind='automatic' AND state IN ('queued','leased')",
                scope_key(current_scope),
            )
            connection.execute("UPDATE feed_state SET policy_version=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                               (version, *scope_key(current_scope)))
            connection.execute(
                "UPDATE feed_catalog SET policy_version=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND decision_source<>'manual'",
                (version, *scope_key(current_scope)),
            )
        connection.execute("UPDATE feed_state SET logical_now_ms=MAX(logical_now_ms,?) WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                           (now_ms, *scope_key(current_scope)))
        return dict(state), bool(baseline), snapshot["digest"]

    return store.with_active_scope_transaction(scope, initialize)


def apply_feed(store: SQLiteAuthorityStore, scope: dict, *, parsed: ParsedFeed, etag: str,
               now: datetime, expected_snapshot_digest: str,
               validation_key: str | None = None,
               before_commit: Callable[[], None] | None = None) -> PollApplyResult:
    """Apply a bounded feed response with one active-authority snapshot CAS."""
    if len(parsed.episodes) > MAX_SCHEDULER_ITEMS:
        raise FeedRejected("scheduler_item_limit")
    now_ms = _timestamp(now)

    def apply(connection: sqlite3.Connection, current_scope: dict, snapshot: dict):
        ensure_schema(connection)
        state = connection.execute(
            "SELECT * FROM feed_state WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
            scope_key(current_scope),
        ).fetchone()
        if state is None:
            raise FeedStoreError("feed_ledger_not_initialized")
        if state["polling_stopped"]:
            raise FeedStoreError("polling_stopped")
        if snapshot["digest"] != expected_snapshot_digest:
            raise AuthorityRejected("snapshot_conflict")
        current_version = policy_version(connection, current_scope, snapshot)
        if state["policy_version"] != current_version:
            raise FeedStoreError("policy_version_changed")
        if validation_key is not None:
            _ensure_receipt_validation_columns(connection)
        policy = next(record["policy"] for record in snapshot["records"] if record["kind"] == "policy")
        snapshot_digest_before_poll = snapshot["digest"]
        snapshot, promoted_before_poll = promote_waiting(
            store, connection, current_scope, snapshot, policy, current_version, now_ms)
        if (state["etag"] == etag and state["initial_sync_complete"]
                and state["applied_policy_version"] == current_version):
            connection.execute(
                "UPDATE feed_state SET last_poll_ms=? WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
                (now_ms, *scope_key(current_scope)),
            )
            if validation_key is not None:
                _save_validation(connection, current_scope, body_key=etag, checked_key=validation_key,
                                 version=current_version, item_count=len(parsed.episodes),
                                 cursor_sequence=state["cursor_sequence"], snapshot_digest=snapshot["digest"],
                                 admitted_count=promoted_before_poll, now_ms=now_ms)
            _complete_poll_event(connection, current_scope, now_ms)
            if before_commit is not None:
                before_commit()
            return PollApplyResult(snapshot["digest"] != snapshot_digest_before_poll or promoted_before_poll > 0,
                                   True, len(parsed.episodes), promoted_before_poll,
                                   state["cursor_sequence"], snapshot["digest"])

        records = active_records(snapshot)
        existing_snapshot = {record["id"]: record for record in records if record["kind"] == "episode"}
        baseline_ids = {row["episode_id"] for row in connection.execute(
            "SELECT episode_id FROM feed_baseline WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
            scope_key(current_scope),
        ).fetchall()}
        existing_ids = set(existing_snapshot)
        duplicate_holds = _duplicate_holds(connection, current_scope, parsed.episodes, existing_ids)
        rules = read_rules(connection, current_scope)
        policy = next(record["policy"] for record in records if record["kind"] == "policy")
        initial_sync = not bool(state["initial_sync_complete"])
        subscription_horizon = state["subscription_horizon_ms"]
        if initial_sync and subscription_horizon is None:
            subscription_horizon = now_ms
        sorted_episodes = sorted(parsed.episodes, key=lambda item: (
            item.published_at_ms if item.published_at_ms is not None else 2**63 - 1,
            item.episode_id,
        ))
        admitted = 0
        evaluated = 0
        next_sequence = state["cursor_sequence"]
        kept_count = active_capacity(connection, current_scope, now_ms)
        limit = policy.get("keptLimit")

        for episode in sorted_episodes:
            item_id = episode.episode_id
            auto_intent_id = None
            prior_record = existing_snapshot.get(item_id)
            prior_catalog = connection.execute(
                "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
                (*scope_key(current_scope), item_id),
            ).fetchone()
            if prior_record is not None:
                prior = prior_record["episode"]
                # Re-listing a row never re-admits a tombstone or a prepared item.
                eligibility = prior["eligibility"]
                decision = prior["decision"]
                duplicate_state = prior["duplicateState"]
                duplicate_members = prior["duplicateMembers"]
                decision_source = prior_catalog["decision_source"] if prior_catalog else "baseline"
                lifecycle = (prior_catalog["lifecycle"] if prior_catalog else
                             ("retired" if eligibility == "excluded" else "present"))
                if eligibility == "excluded" or decision == "skip":
                    if lifecycle != "completed":
                        lifecycle = "retired"
            else:
                prior = None
                eligibility, decision, duplicate_state, duplicate_members = "eligible", "undecided", "none", []
                decision_source, lifecycle = "automatic-policy", "present"
                matches = duplicate_holds.get(item_id, set())
                if matches:
                    duplicate_state = "held"
                    duplicate_members = sorted(matches | {item_id})

                if matches:
                    lifecycle = "held_for_review"
                elif initial_sync:
                    lifecycle = "present"
                elif item_id not in baseline_ids:
                    if (episode.published_at_ms is None or subscription_horizon is None
                            or episode.published_at_ms < subscription_horizon):
                        lifecycle = "held_for_review"
                    elif evaluated >= MAX_RULE_EVALUATIONS_PER_POLL:
                        lifecycle = "held_for_review"
                    else:
                        evaluated += 1
                        try:
                            rule_action, _rule_id = evaluate_rules(rules, title=episode.title, notes=episode.notes)
                        except PolicyRejected:
                            lifecycle = "held_for_review"
                        else:
                            if rule_action == "skip":
                                decision, eligibility, lifecycle = "skip", "excluded", "retired"
                                decision_source = "automatic-rule"
                            elif policy["autoKeep"]:
                                decision = "keep"
                                decision_source = "automatic-rule" if rule_action == "keep" else "automatic-policy"
                    if decision == "keep" and eligibility == "eligible":
                        has_capacity = limit is None or kept_count < limit
                        if has_capacity:
                            kept_count += 1
                            lifecycle = "queued" if policy["autoDownload"] and policy["autoPrepare"] else "present"
                            if lifecycle == "queued":
                                auto_intent_id = enqueue_automatic(
                                    connection, current_scope,
                                    {"episode_id": item_id, "enclosure_url": episode.enclosure_url,
                                     "byte_count": episode.byte_count, "fingerprint": episode.fingerprint},
                                    current_version, now_ms)
                                admitted += 1
                        else:
                            decision = "undecided"
                            lifecycle = "waiting_space"

            next_sequence += 1
            materialized = {
                "episodeID": item_id, "title": episode.title, "notes": episode.notes,
                "guid": episode.guid, "enclosureURL": episode.enclosure_url,
                "publishedAtMilliseconds": episode.published_at_ms,
                "durationMilliseconds": episode.duration_ms, "byteCount": episode.byte_count,
                "fingerprint": episode.fingerprint, "eligibility": eligibility, "decision": decision,
                "decisionSource": decision_source, "duplicateState": duplicate_state,
                "duplicateMembers": duplicate_members, "lifecycle": lifecycle,
                "policyVersion": current_version,
                "intentID": auto_intent_id or (prior_catalog["intent_id"] if prior_catalog else None),
                "preparedRevisionID": prior.get("preparedRevisionID") if prior else None,
                "sequence": episode.published_at_ms if episode.published_at_ms is not None else next_sequence,
            }
            _insert_catalog(connection, current_scope, materialized)
            _set_snapshot_episode(records, {
                "episodeID": item_id, "fingerprint": episode.fingerprint, "eligibility": eligibility,
                "decision": decision, "duplicateState": duplicate_state,
                "duplicateMembers": duplicate_members,
                **({"publishedAtMilliseconds": episode.published_at_ms} if episode.published_at_ms is not None else {}),
                **({"durationMilliseconds": episode.duration_ms} if episode.duration_ms is not None else {}),
                **({"byteCount": episode.byte_count} if episode.byte_count is not None else {}),
                **({"preparedRevisionID": prior["preparedRevisionID"]} if prior and prior.get("preparedRevisionID") else {}),
            })

        next_cursor = next((record["cursor"] for record in records if record["kind"] == "cursor"), None)
        next_cursor = dict(next_cursor or {"sequence": 0, "admission": "incremental"})
        next_cursor["sequence"] = max(next_cursor["sequence"], state["cursor_sequence"]) + 1
        next_cursor["tokenDigest"] = digest({"etag": etag})
        for record in records:
            if record["kind"] == "cursor":
                record["cursor"] = next_cursor
                break
        new_snapshot = make_snapshot(current_scope, records)
        updated = store.replace_active_snapshot(connection, current_scope, snapshot["digest"], new_snapshot)
        connection.execute(
            "UPDATE feed_state SET etag=?,cursor_sequence=?,initial_sync_complete=1,last_poll_ms=?,applied_policy_version=?,subscription_horizon_ms=? "
            "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?",
            (etag, next_cursor["sequence"], now_ms, current_version, subscription_horizon,
             *scope_key(current_scope)),
        )
        connection.execute(
            "INSERT INTO feed_poll_receipts(owner_id,project_id,feed_id,epoch,etag,cursor_sequence,snapshot_digest,admitted_count,created_at_ms) "
            "VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(owner_id,project_id,feed_id,epoch,etag) DO NOTHING",
            (*scope_key(current_scope), etag, next_cursor["sequence"], updated["digest"], admitted, now_ms),
        )
        if validation_key is not None:
            _save_validation(connection, current_scope, body_key=etag, checked_key=validation_key,
                             version=current_version, item_count=len(parsed.episodes),
                             cursor_sequence=next_cursor["sequence"], snapshot_digest=updated["digest"],
                             admitted_count=admitted + promoted_before_poll, now_ms=now_ms)
        _complete_poll_event(connection, current_scope, now_ms)
        if before_commit is not None:
            before_commit()
        return PollApplyResult(True, False, len(parsed.episodes), admitted + promoted_before_poll,
                               next_cursor["sequence"], updated["digest"])

    return store.with_active_scope_transaction(scope, apply)


def etag_key(_etag: str | None, body_sha256: str) -> str:
    """Return byte identity; the server's opaque ETag never controls deduplication."""
    return content_key(body_sha256)
