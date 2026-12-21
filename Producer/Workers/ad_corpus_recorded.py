"""Select recorded cuts only from a successful, source-matched preparation."""

from __future__ import annotations

import json
import math
import sqlite3
from pathlib import Path


def successful_record(item_id: str, revision_id: str, *, library: Path) -> dict | None:
    """Return the newest successful journal status for exactly this item and revision.

    Failed attempts and other revisions never stand in for it. A missing library, table or
    unreadable row yields ``None``; the library is only ever opened read-only.
    """
    if not item_id or not revision_id or not library.is_file():
        return None
    connection = sqlite3.connect(f"file:{library}?mode=ro", uri=True)
    try:
        rows = connection.execute(
            "SELECT CAST(ZSTATUSDATA AS TEXT) FROM ZPREPARATIONRECORD"
            " WHERE ZITEMID = ? ORDER BY ZEMITTEDAT DESC", (item_id,)
        ).fetchall()
    except sqlite3.Error:
        return None
    finally:
        connection.close()
    for (blob,) in rows:
        try:
            status = json.loads(blob or "")
        except (ValueError, TypeError):
            continue
        terminal = status.get("terminalResult") if isinstance(status, dict) else None
        if (isinstance(terminal, dict) and terminal.get("outcome") == "succeeded"
                and terminal.get("revisionID") == revision_id):
            return status
    return None


def record_source_hash(status: dict) -> str | None:
    """The ``sourceHash`` a journal status's pipeline provenance names, if any."""
    evidence = status.get("evidence")
    fields = evidence.get("fields") if isinstance(evidence, dict) else None
    if (isinstance(evidence, dict) and evidence.get("kind") == "podcast-pipeline-provenance"
            and isinstance(fields, dict) and isinstance(fields.get("sourceHash"), str)
            and fields["sourceHash"]):
        return fields["sourceHash"]
    return None


def revision_matches_source(item_id: str, revision_id: str, source_hash: str, *, library: Path) -> bool:
    """Verify a feedback revision's source hash from its successful journal record.

    The match comes from the app-owned preparation provenance, not a copied case sidecar. If the
    revision has no successful record, or its newest successful record lacks the exact source hash,
    it is unavailable and cannot support a handled action.
    """
    if not source_hash:
        return False
    status = successful_record(item_id, revision_id, library=library)
    return status is not None and record_source_hash(status) == source_hash


def recorded_intervals(case: dict, *, library: Path) -> list[tuple[float, float]] | None:
    """Read the latest successful preparation matching the case's input identity.

    A case may additionally pin ``revisionID``. Failed attempts do not supersede
    a successful preparation, and another source's timeline never supplies cuts.
    A matching success with missing or invalid timing is unavailable rather than
    permission to silently fall back to an older preparation.

    Keys follow WiltedDomain/Preparation.swift's Codable terminal/evidence types
    and LocalLibraryStore.pipelineProvenanceEvidenceKind. The caller's score_case
    owns interval union and duration clamping, shared with replay scoring.
    """
    source_hash = case.get("sourceHash")
    revision_id = case.get("revisionID")
    if not isinstance(source_hash, str) or not source_hash or not library.is_file():
        return None
    if "revisionID" in case and (not isinstance(revision_id, str) or not revision_id):
        return None
    connection = sqlite3.connect(f"file:{library}?mode=ro", uri=True)
    try:
        rows = connection.execute(
            "SELECT CAST(ZSTATUSDATA AS TEXT) FROM ZPREPARATIONRECORD"
            " WHERE ZITEMID = ? ORDER BY ZEMITTEDAT DESC", (case["itemID"],)
        ).fetchall()
    finally:
        connection.close()
    for (blob,) in rows:
        try:
            status = json.loads(blob or "")
        except (ValueError, TypeError):
            continue
        if not isinstance(status, dict):
            continue
        terminal, evidence = status.get("terminalResult"), status.get("evidence")
        if not isinstance(terminal, dict) or terminal.get("outcome") != "succeeded":
            continue
        if revision_id is not None and terminal.get("revisionID") != revision_id:
            continue
        if not isinstance(evidence, dict) or evidence.get("kind") != "podcast-pipeline-provenance":
            continue
        fields = evidence.get("fields")
        if not isinstance(fields, dict) or fields.get("sourceHash") != source_hash:
            continue
        timeline = status.get("timeline")
        removed = timeline.get("removed") if isinstance(timeline, dict) else None
        if not isinstance(removed, list):
            return None
        result = []
        for entry in removed:
            if not isinstance(entry, dict):
                return None
            start, end = entry.get("originalStartSeconds"), entry.get("originalEndSeconds")
            if (type(start) not in (int, float) or type(end) not in (int, float)
                    or not math.isfinite(start) or not math.isfinite(end)
                    or not 0 <= start < end):
                return None
            result.append((float(start), float(end)))
        return result
    return None
