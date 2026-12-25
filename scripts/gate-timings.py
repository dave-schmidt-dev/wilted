#!/usr/bin/env python3
"""Remember how long each passing test step took and warn when one slows down.

    gate-timings.py record <step> <seconds>   append one passing run
    gate-timings.py report                    list this commit's slow steps

A step is slow when it takes over 1.5 times the median of its last five passing runs and
at least 60 seconds longer. It only warns: load alone can slow a run, so time never fails
a gate. Timings live in the shared Git directory, so every worktree adds to one history.
"""
from __future__ import annotations

import json
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

RATIO = 1.5
EXTRA_SECONDS = 60
WINDOW = 5
KEEP_LINES = 4000


def git(*arguments: str) -> str:
    return subprocess.run(["git", "rev-parse", *arguments], capture_output=True, text=True, check=True).stdout.strip()


def load(path: Path) -> list[dict]:
    rows = []
    if path.exists():
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                row = json.loads(line)
                rows.append({"step": str(row["step"]), "seconds": float(row["seconds"]), "commit": str(row["commit"]),
                             "at": float(row["at"]), "usual": row.get("usual")})
            except (ValueError, KeyError, TypeError):
                continue
    return rows


def usual_seconds(rows: list[dict], step: str) -> float | None:
    """Median of the last passing runs that were not slow themselves, once there are three."""
    recent = [row["seconds"] for row in rows if row["step"] == step and row["usual"] is None][-WINDOW:]
    return statistics.median(recent) if len(recent) >= 3 else None


def is_slow(seconds: float, usual: float | None) -> bool:
    return usual is not None and seconds > usual * RATIO and seconds - usual >= EXTRA_SECONDS


def main(arguments: list[str]) -> int:
    try:
        path = Path(git("--path-format=absolute", "--git-common-dir")) / "wilted-gate-timings.jsonl"
        commit = git("HEAD")
        rows = load(path)
        if len(arguments) == 3 and arguments[0] == "record" and re.fullmatch(r"[a-z0-9-]+", arguments[1]):
            step, seconds = arguments[1], float(arguments[2])
            usual = usual_seconds(rows, step)
            row = {"step": step, "seconds": seconds, "commit": commit, "at": time.time()}
            if is_slow(seconds, usual):
                row["usual"] = usual
            with path.open("a", encoding="utf-8") as handle:
                handle.write(json.dumps(row) + "\n")
            if len(rows) > KEEP_LINES:
                path.write_text("".join(json.dumps(item) + "\n" for item in (rows + [row])[-KEEP_LINES // 2:]),
                                encoding="utf-8")
        elif arguments == ["report"]:
            for row in rows:
                if row["commit"] == commit and row["usual"] is not None and time.time() - row["at"] < 7200:
                    print(f"gate.slower step={row['step']} seconds={row['seconds']:.0f} usual={row['usual']:.0f}",
                          file=sys.stderr)
        else:
            print("usage: gate-timings.py record <step> <seconds> | report", file=sys.stderr)
            return 64
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"gate-timings: {error}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
