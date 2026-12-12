"""Authenticated, descriptor-checked range reads for one ready revision."""

from __future__ import annotations

import re
import sqlite3
from dataclasses import dataclass
from typing import Any

from Server.authority_store import SQLiteAuthorityStore
from Server.catalog import CatalogRejected, resolve_media_target
from Server.catalog_store import ensure_catalog_schema, initialize_catalog_scope
from Server.media import LocalObjectRangeReader, MediaRejected
from Server.proof import ProofRejected
from Server.ranges import ByteRange, parse_range


_HASH = re.compile(r"[0-9a-f]{64}\Z")
_IDENTITY = re.compile(r"[A-Za-z0-9._:-]{1,512}\Z")


@dataclass(frozen=True, slots=True)
class MediaAPIReply:
    """A bounded HTTP-shaped response without any listener side effect."""

    status: int
    body: bytes
    headers: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True, slots=True)
class MediaReadPlan:
    """Immutable object-read instructions created only after request authorization."""

    object_key: str
    generation: int
    expected_length: int
    expected_sha256: str
    media_type: str
    byte_range: ByteRange
    episode_id: str
    manifest_sha256: str
    revision_id: str


def plan_range(connection: sqlite3.Connection, store: SQLiteAuthorityStore, scope: dict[str, Any],
               body: dict[str, Any], range_header: str | None,
               *, allow_fixture_provider: bool = False) -> MediaAPIReply | MediaReadPlan:
    """Validate authorization-bound metadata and return a read plan without file I/O."""
    if not isinstance(body, dict) or set(body) != {
        "scope", "episodeID", "revisionID", "manifestSHA256", "sha256", "byteCount",
        "generation", "etag",
    }:
        return _error(400, "invalid_request")
    if (not isinstance(body["episodeID"], str) or _IDENTITY.fullmatch(body["episodeID"]) is None
            or not isinstance(body["revisionID"], str) or _IDENTITY.fullmatch(body["revisionID"]) is None
            or not isinstance(body["manifestSHA256"], str) or _HASH.fullmatch(body["manifestSHA256"]) is None
            or not isinstance(body["sha256"], str) or _HASH.fullmatch(body["sha256"]) is None
            or type(body["byteCount"]) is not int or not 0 < body["byteCount"] <= 250 * 1024 * 1024
            or type(body["generation"]) is not int or body["generation"] < 0
            or not isinstance(body["etag"], str) or len(body["etag"]) > 160):
        return _error(400, "invalid_request")
    ensure_catalog_schema(connection)
    initialize_catalog_scope(connection, scope)
    try:
        target = resolve_media_target(
            connection, store, scope, episode_id=body["episodeID"], revision_id=body["revisionID"],
            manifest_sha256=body["manifestSHA256"], sha256=body["sha256"],
            byte_count=body["byteCount"], allow_fixture_provider=allow_fixture_provider,
        )
    except CatalogRejected:
        return _error(404, "revision_unavailable")
    if (target["generation"] != body["generation"] or target["etag"] != body["etag"]):
        return _error(409, "revision_changed")
    try:
        byte_range = parse_range(range_header, total_bytes=target["byteCount"])
    except ProofRejected as error:
        if str(error) == "range_unsatisfiable":
            return MediaAPIReply(416, b"", (("content-range", f"bytes */{target['byteCount']}"),))
        return _error(400, "invalid_range")
    return MediaReadPlan(
        object_key=target["objectKey"], generation=target["generation"],
        expected_length=target["byteCount"], expected_sha256=target["sha256"],
        media_type=target["mediaType"], byte_range=byte_range,
        episode_id=body["episodeID"], manifest_sha256=target["manifestSHA256"],
        revision_id=target["revisionID"],
    )


def serve_range(plan: MediaReadPlan, reader: LocalObjectRangeReader | None) -> MediaAPIReply:
    """Read a preauthorized immutable range after the authority transaction commits."""
    if reader is None:
        return _error(503, "media_unavailable")
    try:
        chunk = reader.read(
            object_key=plan.object_key, generation=plan.generation,
            expected_length=plan.expected_length, expected_sha256=plan.expected_sha256,
            media_type=plan.media_type, byte_range=plan.byte_range,
        )
    except MediaRejected:
        return _error(503, "media_unavailable")
    headers = (
        ("accept-ranges", "bytes"),
        ("content-length", str(len(chunk.data))),
        ("content-range", f"bytes {plan.byte_range.start}-{plan.byte_range.end}/{chunk.total_bytes}"),
        ("content-type", chunk.content_type),
        ("etag", chunk.etag),
        ("x-wilted-episode-id", plan.episode_id),
        ("x-wilted-generation", str(plan.generation)),
        ("x-wilted-manifest-sha256", plan.manifest_sha256),
        ("x-wilted-revision-id", plan.revision_id),
        ("x-wilted-sha256", plan.expected_sha256),
    )
    return MediaAPIReply(206, chunk.data, headers)


def _error(status: int, code: str) -> MediaAPIReply:
    import json

    body = json.dumps({"accepted": False, "errorCode": code, "protocolVersion": 1},
                      sort_keys=True, separators=(",", ":")).encode("utf-8")
    return MediaAPIReply(status, body, (("content-type", "application/json"),))
