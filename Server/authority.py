"""Request boundary for the isolated preparation-authority ledger."""

from __future__ import annotations

from typing import Any

from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore
from Server.authority_snapshot import SnapshotError, validate_scope


def handle_request(store: SQLiteAuthorityStore, request: Any) -> dict[str, Any]:
    """Handle one wire request and return a typed accepted or denied reply."""
    try:
        return store.handle(request)
    except AuthorityRejected as error:
        return store.rejected_reply(request, error)
    except SnapshotError:
        try:
            validate_scope(request.get("scope") if isinstance(request, dict) else None)
        except SnapshotError:
            raise
        return store.rejected_reply(request, AuthorityRejected("invalid_request"))
