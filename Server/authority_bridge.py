"""One-request local bridge for Swift/Python authority contract tests."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

from Server.authority import handle_request
from Server.authority_store import AuthorityRejected, SQLiteAuthorityStore


def _canonical(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store-dir", required=True, type=Path)
    arguments = parser.parse_args()
    try:
        raw = sys.stdin.buffer.readline(2_000_001)
        if not raw or len(raw) > 2_000_000 or sys.stdin.buffer.read(1):
            raise ValueError("invalid bridge input")
        request = json.loads(raw)
        store = SQLiteAuthorityStore.for_synthetic_test_directory(arguments.store_dir)
        fixture_path = Path(__file__).parent / "tests" / "fixtures" / "authority.json"
        fixture = json.loads(fixture_path.read_text(encoding="utf-8"))
        # This test-only bridge provisions one checked-in synthetic identity;
        # untrusted RPC fields can never create an owner or feed.
        store.seed_missing_local_scope(fixture["snapshot"]["scope"])
        reply = handle_request(store, request)
        sys.stdout.write(_canonical(reply) + "\n")
        return 0
    except (AuthorityRejected, ValueError, OSError, json.JSONDecodeError):
        # Never echo request content, filesystem details, or exception text.
        sys.stdout.write('{"accepted":false,"errorCode":"invalid_request","protocolVersion":1}\n')
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
