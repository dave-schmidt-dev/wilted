"""Owner-scoped, bounded projection of verified server-ready episodes."""

from __future__ import annotations

import hashlib
import json
import re
import sqlite3
from typing import Any

from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.catalog_store import ensure_catalog_schema, ensure_episode_order, initialize_catalog_scope
from Server.cleanup import revision_object_key
from Server.manifest import validate_manifest
from Server.runtime import ENGINE_VERSION
from Server.store import scope_key


PAGE_SIZE_MAX = 50
_HASH = re.compile(r"[0-9a-f]{64}\Z")
_TOMBSTONES = frozenset({"retired", "completed", "cancelled"})
_EFFECTIVE_RESULTS = frozenset({"accepted", "queued", "already_completed", "already_visible"})


class CatalogRejected(ValueError):
    """A catalog request or stored ready record is not safe to publish."""


def resolve_media_target(connection: sqlite3.Connection, store: SQLiteAuthorityStore,
                         scope: dict[str, Any], *, episode_id: str, revision_id: str,
                         manifest_sha256: str, sha256: str, byte_count: int,
                         allow_fixture_provider: bool = False) -> dict[str, Any]:
    """Resolve one current snapshot revision to its trusted immutable object row."""
    authority = store._require_active(connection, scope)
    store._require_identity(authority, scope)
    snapshot = store._snapshot(authority)
    episodes = _snapshot_episodes(snapshot)
    episode = episodes.get(episode_id)
    item = connection.execute(
        "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
        (*scope_key(scope), episode_id),
    ).fetchone()
    if item is None or episode is None or item["prepared_revision_id"] != revision_id:
        raise CatalogRejected("revision_unavailable")
    deleted = connection.execute(
        "SELECT 1 FROM cloud_catalog_tombstones WHERE owner_id=? AND project_id=? AND feed_id=? "
        "AND epoch=? AND episode_id=?",
        (*scope_key(scope), episode_id),
    ).fetchone()
    if deleted is not None:
        raise CatalogRejected("revision_unavailable")
    projection = _project_episode(connection, scope, item, episode,
                                  allow_fixture_provider=allow_fixture_provider)
    revision = projection.get("revision")
    if (projection["state"] != "ready" or not isinstance(revision, dict)
            or revision.get("revisionID") != revision_id
            or revision.get("manifestSHA256") != manifest_sha256
            or revision.get("sha256") != sha256 or revision.get("byteCount") != byte_count):
        raise CatalogRejected("revision_unavailable")
    resolved = verified_revision_record(connection, scope, episode_id, revision_id,
                                        intent_id=item["intent_id"],
                                        allow_fixture_provider=allow_fixture_provider)
    if resolved is None:
        raise CatalogRejected("revision_unavailable")
    metadata, row = resolved
    return {
        "revisionID": metadata["revisionID"], "manifestSHA256": metadata["manifestSHA256"],
        "sha256": metadata["sha256"], "byteCount": metadata["byteCount"],
        "mediaType": metadata["mediaType"], "generation": metadata["generation"],
        "etag": metadata["etag"], "objectKey": row["object_key"],
    }


def validate_catalog_request(value: Any) -> tuple[int, int, str | None]:
    """Validate the bounded event cursor and optional snapshot-page key."""
    if not isinstance(value, dict) or set(value) != {
        "scope", "afterSequence", "pageSize", "snapshotSequence", "afterEpisodeID",
    }:
        raise CatalogRejected("invalid_request")
    after = value["afterSequence"]
    size = value["pageSize"]
    snapshot = value["snapshotSequence"]
    after_id = value["afterEpisodeID"]
    if type(after) is not int or after < 0 or after >= 2**63:
        raise CatalogRejected("invalid_cursor")
    if type(size) is not int or not 1 <= size <= PAGE_SIZE_MAX:
        raise CatalogRejected("invalid_page_size")
    if snapshot is not None and (type(snapshot) is not int or snapshot < 0 or snapshot >= 2**63):
        raise CatalogRejected("invalid_snapshot_cursor")
    if after_id is not None and (not isinstance(after_id, str) or len(after_id.encode("utf-8")) > 512):
        raise CatalogRejected("invalid_page_key")
    if (snapshot is None) != (after_id is None):
        raise CatalogRejected("invalid_page_key")
    return after, size, after_id


def read_catalog_page(connection: sqlite3.Connection, store: SQLiteAuthorityStore,
                      scope: dict[str, Any], request: dict[str, Any], *,
                      allow_fixture_provider: bool = False) -> dict[str, Any]:
    """Read one incremental page or one page of a pinned full snapshot."""
    after, size, after_id = validate_catalog_request(request)
    row = store._require_active(connection, scope)
    store._require_identity(row, scope)
    snapshot = store._snapshot(row)
    ensure_catalog_schema(connection)
    initialize_catalog_scope(connection, scope)
    current_max = _max_event(connection, scope)
    if after_id is not None:
        return _snapshot_page(connection, scope, snapshot, size, current_max,
                              request["snapshotSequence"], after_id,
                              allow_fixture_provider=allow_fixture_provider)
    floor = _event_floor(connection, scope)
    reset = after == 0 or after > current_max or (floor is not None and after < floor - 1)
    if reset:
        return _snapshot_page(connection, scope, snapshot, size, current_max, current_max, None,
                              allow_fixture_provider=allow_fixture_provider)
    return _event_page(connection, scope, snapshot, size, after, current_max,
                       allow_fixture_provider=allow_fixture_provider)


def _snapshot_page(connection: sqlite3.Connection, scope: dict[str, Any], snapshot: dict[str, Any],
                   size: int, current_max: int, pinned: int, after_id: str | None, *,
                   allow_fixture_provider: bool) -> dict[str, Any]:
    if pinned != current_max:
        raise CatalogRejected("stale_snapshot")
    identities = connection.execute(
        "SELECT episode_id FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? "
        "AND episode_id>? UNION SELECT episode_id FROM cloud_catalog_tombstones "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id>? "
        "ORDER BY episode_id LIMIT ?",
        (*scope_key(scope), after_id or "", *scope_key(scope), after_id or "", size + 1),
    ).fetchall()
    selected = identities[:size]
    has_more = len(identities) > size
    next_id = selected[-1]["episode_id"] if has_more and selected else None
    snapshot_episodes = _snapshot_episodes(snapshot)
    episodes: list[dict[str, Any]] = []
    for identity in selected:
        episode_id = identity["episode_id"]
        deleted = connection.execute(
            "SELECT event_id,reason FROM cloud_catalog_tombstones WHERE owner_id=? AND project_id=? "
            "AND feed_id=? AND epoch=? AND episode_id=?",
            (*scope_key(scope), episode_id),
        ).fetchone()
        if deleted is not None:
            episodes.append({"episodeID": episode_id,
                            "serverSequence": _server_sequence(connection, scope, episode_id),
                             "state": "removed", "tombstone": True, "reason": deleted["reason"]})
            continue
        item = connection.execute(
            "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
            (*scope_key(scope), episode_id),
        ).fetchone()
        if item is not None:
            episodes.append(_project_episode(connection, scope, item,
                                             snapshot_episodes.get(episode_id),
                                             allow_fixture_provider=allow_fixture_provider))
    return {
        "protocolVersion": 1, "resetRequired": True, "snapshotSequence": pinned,
        "nextCursor": pinned if not has_more else None, "nextEpisodeID": next_id,
        "complete": not has_more, "episodes": episodes[:size],
    }


def _event_page(connection: sqlite3.Connection, scope: dict[str, Any], snapshot: dict[str, Any],
                size: int, after: int, current_max: int, *, allow_fixture_provider: bool) -> dict[str, Any]:
    events = connection.execute(
        "SELECT event_id,episode_id,event_kind FROM cloud_catalog_events "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND event_id>? "
        "ORDER BY event_id LIMIT ?",
        (*scope_key(scope), after, size + 1),
    ).fetchall()
    selected = events[:size]
    snapshot_episodes = _snapshot_episodes(snapshot)
    latest: dict[str, sqlite3.Row] = {}
    for event in selected:
        latest[event["episode_id"]] = event
    changes: list[dict[str, Any]] = []
    for event in sorted(latest.values(), key=lambda entry: entry["event_id"]):
        if event["event_kind"] == "baseline" or not event["episode_id"]:
            # The baseline event advances a client past the initial watermark;
            # it is not an episode row and must never be projected as a tombstone.
            continue
        episode_id = event["episode_id"]
        deleted = connection.execute(
            "SELECT reason FROM cloud_catalog_tombstones WHERE owner_id=? AND project_id=? "
            "AND feed_id=? AND epoch=? AND episode_id=?",
            (*scope_key(scope), episode_id),
        ).fetchone()
        if deleted is not None:
            changes.append({"episodeID": episode_id,
                            "serverSequence": _server_sequence(connection, scope, episode_id),
                            "state": "removed", "tombstone": True, "reason": deleted["reason"]})
            continue
        if event["event_kind"] == "deleted":
            changes.append({"episodeID": episode_id,
                            "serverSequence": _server_sequence(connection, scope, episode_id),
                            "state": "removed", "tombstone": True})
            continue
        item = connection.execute(
            "SELECT * FROM feed_catalog WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=? AND episode_id=?",
            (*scope_key(scope), episode_id),
        ).fetchone()
        if item is None:
            changes.append({"episodeID": episode_id,
                            "serverSequence": _server_sequence(connection, scope, episode_id),
                            "state": "removed", "tombstone": True})
        else:
            changes.append(_project_episode(connection, scope, item, snapshot_episodes.get(episode_id),
                                            allow_fixture_provider=allow_fixture_provider))
    cursor = selected[-1]["event_id"] if selected else max(after, current_max)
    return {
        "protocolVersion": 1, "resetRequired": False, "snapshotSequence": None,
        "nextCursor": cursor, "complete": len(events) <= size, "changes": changes,
    }


def _project_episode(connection: sqlite3.Connection, scope: dict[str, Any], item: sqlite3.Row,
                     episode: dict[str, Any] | None, *,
                     allow_fixture_provider: bool = False) -> dict[str, Any]:
    episode_id = item["episode_id"]
    published = item["published_ms"]
    lifecycle = item["lifecycle"]
    row_admitted = (item["eligibility"] == "eligible" and item["decision"] != "skip"
                    and item["duplicate_state"] not in {"held", "same"}
                    and lifecycle not in _TOMBSTONES)
    eligibility = episode.get("eligibility") if episode else item["eligibility"]
    decision = episode.get("decision") if episode else item["decision"]
    duplicate_state = episode.get("duplicateState") if episode else item["duplicate_state"]
    duplicate_members = episode.get("duplicateMembers") if episode else _load_ids(item["duplicate_members"])
    revision_id = episode.get("preparedRevisionID") if episode else item["prepared_revision_id"]
    row_revision = item["prepared_revision_id"]
    revision_record = None
    snapshot_admitted = (episode is not None and eligibility == "eligible" and decision != "skip"
                         and duplicate_state not in {"held", "same"})
    if row_revision != revision_id or (item["intent_id"] is not None and episode is None):
        revision = None
    elif (lifecycle in _TOMBSTONES or eligibility == "excluded" or decision == "skip"
          or duplicate_state in {"held", "same"} or not row_admitted or not snapshot_admitted):
        revision = None
    else:
        revision_record = verified_revision_record(connection, scope, episode_id, revision_id,
                                                   intent_id=item["intent_id"],
                                                   allow_fixture_provider=allow_fixture_provider)
        revision = revision_record[0] if revision_record else None
    revision_epoch = revision_record[1]["epoch"] if revision_record else 0
    revision_for_restore = revision_record[1]["revision_id"] if revision_record else None
    prior_tombstone = later_tombstone(connection, scope, episode_id, revision_epoch, revision_for_restore)
    listener_tombstone = listener_state(connection, scope, episode_id, revision_for_restore)
    if lifecycle in _TOMBSTONES or prior_tombstone:
        state = "completed" if lifecycle == "completed" or prior_tombstone == "completed" else "removed"
        is_tombstone = True
        revision = None
    elif listener_tombstone is not None:
        state = listener_tombstone
        is_tombstone = True
        revision = None
    elif duplicate_state in {"held", "same"}:
        state = "held"
        is_tombstone = False
        revision = None
    elif revision is not None:
        state = "ready"
        is_tombstone = False
    else:
        state = "present"
        is_tombstone = False
    result: dict[str, Any] = {
        "episodeID": episode_id,
        "serverSequence": _server_sequence(connection, scope, episode_id),
        "title": item["title"], "publishedAtMilliseconds": published,
        "durationMilliseconds": item["duration_ms"], "byteCount": item["byte_count"],
        "decision": decision, "eligibility": eligibility, "duplicateState": duplicate_state,
        "duplicateMembers": duplicate_members, "state": state, "tombstone": is_tombstone,
    }
    if revision is not None:
        result["revision"] = revision
    return result


def _verified_revision(connection: sqlite3.Connection, scope: dict[str, Any], episode_id: str,
                       revision_id: str | None, *, allow_fixture_provider: bool = False) -> dict[str, Any] | None:
    verified = verified_revision_record(connection, scope, episode_id, revision_id,
                                        allow_fixture_provider=allow_fixture_provider)
    return verified[0] if verified is not None else None


def verified_revision_record(connection: sqlite3.Connection, scope: dict[str, Any], episode_id: str,
                             revision_id: str | None, *,
                             intent_id: str | None = None,
                             allow_tombstone_override: bool = False,
                             allow_fixture_provider: bool = False) -> tuple[dict[str, Any], sqlite3.Row] | None:
    """Return an immutable ready revision together with its verified publication row."""
    if not isinstance(revision_id, str):
        return None
    rows = connection.execute(
        "SELECT r.*,o.content_hash AS source_hash_verified,o.byte_count AS source_bytes,o.etag AS source_etag "
        "FROM feed_revisions r JOIN feed_originals o ON o.owner_id=r.owner_id AND o.project_id=r.project_id "
        "AND o.feed_id=r.feed_id AND o.epoch=r.epoch AND o.episode_id=r.episode_id AND o.intent_id=r.intent_id "
        "JOIN feed_state f ON f.owner_id=r.owner_id AND f.project_id=r.project_id "
        "AND f.feed_id=r.feed_id AND f.epoch=r.epoch "
        "JOIN feed_catalog c ON c.owner_id=r.owner_id AND c.project_id=r.project_id "
        "AND c.feed_id=r.feed_id AND c.epoch=r.epoch AND c.episode_id=r.episode_id "
        "AND c.prepared_revision_id=r.revision_id AND c.lifecycle='ready' "
        "WHERE r.owner_id=? AND r.project_id=? AND r.feed_id=? AND r.episode_id=? "
        "AND r.revision_id=? AND f.producer_id=? AND r.epoch<=? "
        "AND (? IS NULL OR r.intent_id=?) ORDER BY r.epoch DESC",
        (scope["ownerID"], scope["projectID"], scope["feedID"], episode_id, revision_id,
         scope["producerID"], scope["epoch"], intent_id, intent_id),
    ).fetchall()
    for row in rows:
        if (not allow_tombstone_override
                and _is_revoked_by_later_tombstone(connection, scope, episode_id,
                                                   row["epoch"], row["revision_id"])):
            continue
        try:
            manifest_bytes = row["manifest_json"].encode("utf-8")
            manifest = json.loads(row["manifest_json"], object_pairs_hook=_unique_pairs,
                                  parse_constant=lambda _value: (_ for _ in ()).throw(ValueError("invalid_manifest")))
            if not isinstance(manifest, dict):
                continue
            digest = hashlib.sha256(manifest_bytes).hexdigest()
            if digest != row["manifest_sha256"] or _HASH.fullmatch(digest) is None:
                continue
            audio = manifest.get("audio")
            if not isinstance(audio, dict):
                continue
            if (row["source_hash_verified"] != row["source_hash"]
                    or row["pipeline_revision"] != ENGINE_VERSION
                    or type(row["generation"]) is not int or row["generation"] < 0
                    or type(row["duration_ms"]) is not int or row["duration_ms"] <= 0
                    or type(row["byte_count"]) is not int or row["byte_count"] <= 0
                    or not isinstance(row["content_hash"], str)
                    or not row["content_hash"].startswith("sha256:")
                    or row["content_hash"] != "sha256:" + str(audio.get("sha256"))
                    or round(float(audio.get("durationSeconds", 0)) * 1000) != row["duration_ms"]):
                continue
            object_scope = dict(scope, epoch=row["epoch"])
            if row["object_key"] != revision_object_key(object_scope, row["revision_id"]):
                continue
            expected_source = {"sha256": row["source_hash"], "byteCount": row["source_bytes"],
                               "etag": row["source_etag"]}
            expected_audio = {"sha256": row["content_hash"].removeprefix("sha256:"),
                              "byteCount": row["byte_count"], "mediaType": audio.get("mediaType"),
                              "durationSeconds": audio.get("durationSeconds")}
            encoded, validated_digest = validate_manifest(
                manifest, episode_id=episode_id, policy_version=row["policy_version"],
                expected_source=expected_source, expected_audio=expected_audio,
                allow_synthetic_fixture=False, allow_fixture_provider=allow_fixture_provider,
            )
            if encoded != manifest_bytes or validated_digest != digest:
                continue
            return ({
                "revisionID": row["revision_id"], "manifestSHA256": digest,
                "sha256": expected_audio["sha256"], "byteCount": row["byte_count"],
                "mediaType": audio["mediaType"], "durationMilliseconds": row["duration_ms"],
                "generation": row["generation"],
                "etag": f'"sha256-{expected_audio["sha256"]}-{row["generation"]}"',
                "provenance": manifest["provenance"],
                "intentID": row["intent_id"], "policyDigest": row["policy_version"],
                "preparedAtMilliseconds": row["published_at_ms"],
                "chapters": manifest["chapters"],
            }, row)
        except (ValueError, TypeError, KeyError, UnicodeEncodeError, json.JSONDecodeError):
            continue
    return None


def listener_state(connection: sqlite3.Connection, scope: dict[str, Any], episode_id: str,
                   revision_id: str | None) -> str | None:
    """Resolve removal or completion for one revision. Completion remains final."""
    if revision_id is None:
        return None
    rows = connection.execute(
        "SELECT action,result_code FROM cloud_listener_operations WHERE owner_id=? AND project_id=? "
        "AND feed_id=? AND producer_id=? AND episode_id=? AND revision_id=? AND accepted_epoch<=? "
        "ORDER BY operation_sequence",
        (scope["ownerID"], scope["projectID"], scope["feedID"], scope["producerID"],
         episode_id, revision_id, scope["epoch"]),
    ).fetchall()
    state: str | None = None
    for row in rows:
        if row["result_code"] not in _EFFECTIVE_RESULTS:
            continue
        if row["action"] == "completed":
            state = "completed"
        elif row["action"] == "removed" and state != "completed":
            state = "removed"
        elif row["action"] == "restore" and state != "completed":
            state = None
    return state


def later_tombstone(connection: sqlite3.Connection, scope: dict[str, Any], episode_id: str,
                    revision_epoch: int, revision_id: str | None) -> str | None:
    """Find a retirement or completion still effective for this revision."""
    row = connection.execute(
        "SELECT c.lifecycle,c.epoch FROM feed_catalog c JOIN feed_state f ON f.owner_id=c.owner_id "
        "AND f.project_id=c.project_id AND f.feed_id=c.feed_id AND f.epoch=c.epoch "
        "WHERE c.owner_id=? AND c.project_id=? AND c.feed_id=? AND c.episode_id=? "
        "AND f.producer_id=? AND c.epoch>=? AND c.epoch<=? "
        "AND c.lifecycle IN ('retired','completed','cancelled') "
        "ORDER BY CASE WHEN c.lifecycle='completed' THEN 0 ELSE 1 END,c.epoch DESC LIMIT 1",
        (scope["ownerID"], scope["projectID"], scope["feedID"], episode_id,
         scope["producerID"], revision_epoch, scope["epoch"]),
    ).fetchone()
    if row is None:
        return None
    if row["lifecycle"] == "completed":
        return "completed"
    if _has_explicit_restore(connection, scope, episode_id, revision_id, row["epoch"]):
        return None
    return row["lifecycle"]


def _is_revoked_by_later_tombstone(connection: sqlite3.Connection, scope: dict[str, Any],
                                   episode_id: str, revision_epoch: int, revision_id: str) -> bool:
    return later_tombstone(connection, scope, episode_id, revision_epoch, revision_id) is not None


def _has_explicit_restore(connection: sqlite3.Connection, scope: dict[str, Any], episode_id: str,
                          revision_id: str | None, tombstone_epoch: int) -> bool:
    if revision_id is None:
        return False
    operation = connection.execute(
        "SELECT action,revision_id,result_code FROM cloud_listener_operations WHERE owner_id=? AND project_id=? "
        "AND feed_id=? AND producer_id=? AND episode_id=? AND accepted_epoch>=? AND accepted_epoch<=? "
        "AND revision_id=? AND result_code IN ('accepted','queued','already_visible') "
        "ORDER BY operation_sequence DESC LIMIT 1",
        (scope["ownerID"], scope["projectID"], scope["feedID"], scope["producerID"], episode_id,
         tombstone_epoch, scope["epoch"], revision_id),
    ).fetchone()
    return operation is not None and operation["action"] == "restore" and operation["revision_id"] == revision_id


def _snapshot_episodes(snapshot: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return {record["id"]: record["episode"] for record in snapshot["records"]
            if record.get("kind") == "episode" and isinstance(record.get("episode"), dict)}


def _load_ids(value: str) -> list[str]:
    try:
        parsed = json.loads(value)
    except (TypeError, json.JSONDecodeError):
        return []
    return parsed if isinstance(parsed, list) and all(isinstance(item, str) for item in parsed) else []


def _max_event(connection: sqlite3.Connection, scope: dict[str, Any]) -> int:
    row = connection.execute(
        "SELECT COALESCE(MAX(event_id),0) AS value FROM cloud_catalog_events "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?", scope_key(scope),
    ).fetchone()
    return int(row["value"])


def _event_floor(connection: sqlite3.Connection, scope: dict[str, Any]) -> int | None:
    row = connection.execute(
        "SELECT MIN(event_id) AS value FROM cloud_catalog_events "
        "WHERE owner_id=? AND project_id=? AND feed_id=? AND epoch=?", scope_key(scope),
    ).fetchone()
    return int(row["value"]) if row["value"] is not None else None


def _server_sequence(connection: sqlite3.Connection, scope: dict[str, Any], episode_id: str) -> int:
    """Return an episode's stable order independently of the change cursor."""
    return ensure_episode_order(connection, scope, episode_id)


def _unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    value: dict[str, Any] = {}
    for key, child in pairs:
        if key in value:
            raise ValueError("duplicate_key")
        value[key] = child
    return value
