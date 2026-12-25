#!/usr/bin/env python3
"""Remember that a slow check passed, keyed to everything it read.

    reusable-check.py key [--value NAME=TEXT]... PATH...
    reusable-check.py fresh  <check> <key>
    reusable-check.py record <check> <key>

`key` hashes each file (or every file below each directory) by name and content, plus
the given values. `fresh` exits 0 only when that exact key passed within MAX_AGE_DAYS.
Records live in the shared Git directory, so every worktree of this clone can use them.
Anything unreadable, malformed or outside a repository counts as "not passed yet".
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

# The same limit as the native test receipts (release_tools legReceipts.maxAgeDays).
MAX_AGE_DAYS = 14
IGNORED = {"__pycache__", ".DS_Store"}


def files_below(path: Path) -> list[tuple[str, Path]]:
    if path.is_symlink():
        raise ValueError(f"input is a symlink: {path}")
    if path.is_file():
        return [(path.name, path)]
    if not path.is_dir():
        raise ValueError(f"input is missing: {path}")
    found = []
    for item in sorted(path.rglob("*")):
        relative = item.relative_to(path)
        if IGNORED.intersection(relative.parts) or (item.is_dir() and not item.is_symlink()):
            continue
        if item.is_symlink() or not item.is_file():
            raise ValueError(f"input is not a regular file: {item}")
        found.append((f"{path.name}/{relative.as_posix()}", item))
    if not found:
        raise ValueError(f"input directory is empty: {path}")
    return found


def key_for(paths: list[Path], values: list[str]) -> str:
    digest = hashlib.sha256()
    for value in values:
        name, separator, text = value.partition("=")
        if not separator or not name or not text.strip():
            raise ValueError(f"value must be NAME=TEXT with text: {name}")
        digest.update(json.dumps(["value", name, text]).encode())
    for index, path in enumerate(paths):
        for name, item in files_below(path):
            with item.open("rb") as handle:
                content = hashlib.file_digest(handle, "sha256").hexdigest()
            digest.update(json.dumps(["file", index, name, content]).encode())
    return digest.hexdigest()


def record_path(check: str, key: str) -> Path:
    if not re.fullmatch(r"[a-z0-9-]+", check) or not re.fullmatch(r"[0-9a-f]{64}", key):
        raise ValueError("invalid check name or key")
    common = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
        capture_output=True, text=True, check=True).stdout.strip()
    return Path(common) / "wilted-reusable-checks" / check / f"{key}.json"


def is_fresh(check: str, key: str, now: float) -> bool:
    document = json.loads(record_path(check, key).read_text(encoding="utf-8"))
    age = now - float(document["passedAt"])
    return document["check"] == check and document["key"] == key and 0 <= age <= MAX_AGE_DAYS * 86400


def record(check: str, key: str, now: float) -> None:
    path = record_path(check, key)
    path.parent.mkdir(parents=True, exist_ok=True)
    for old in path.parent.glob("*.json"):
        if now - old.stat().st_mtime > MAX_AGE_DAYS * 86400:
            old.unlink(missing_ok=True)
    descriptor, temporary = tempfile.mkstemp(dir=path.parent, prefix=".new-")
    with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
        json.dump({"check": check, "key": key, "passedAt": now}, handle)
    os.replace(temporary, path)


def main(arguments: list[str]) -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)
    key_parser = commands.add_parser("key")
    key_parser.add_argument("--value", action="append", default=[])
    key_parser.add_argument("paths", nargs="+", type=Path)
    for name in ("fresh", "record"):
        command = commands.add_parser(name)
        command.add_argument("check")
        command.add_argument("key")
    options = parser.parse_args(arguments)
    try:
        if options.command == "key":
            print(key_for(options.paths, options.value))
        elif options.command == "fresh":
            return 0 if is_fresh(options.check, options.key, time.time()) else 1
        else:
            record(options.check, options.key, time.time())
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as error:
        if options.command != "fresh":
            print(f"reusable-check: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
