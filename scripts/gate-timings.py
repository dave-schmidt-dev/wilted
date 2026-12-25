#!/usr/bin/env python3
"""Record how long each passing test step took and check it against its time budget.

    gate-timings.py record <step> <seconds>   append one passing run
    gate-timings.py stages                    print each step's median, for `testbetter budget record`
    gate-timings.py report                    name this commit's steps that are over budget

The budgets are in scripts/test-time-budgets.json and `testbetter budget check` compares them
(the testbetter checkout beside this one, or TESTBETTER_HOME). Raise a budget only in the change
that needs it. The report only warns: load alone can slow a run, so time never fails a gate.
Timings live in the shared Git directory, so every worktree adds to one history.
"""
from __future__ import annotations

import json
import os
import re
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

WINDOW = 5
SHORTEST_BUDGETED_SECONDS = 10
REPORT_AGE_SECONDS = 7200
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
                             "at": float(row["at"])})
            except (ValueError, KeyError, TypeError):
                continue
    return rows


def record(path: Path, step: str, seconds: float) -> None:
    rows = load(path) + [{"step": step, "seconds": seconds, "commit": git("HEAD"), "at": time.time()}]
    if len(rows) > KEEP_LINES:
        path.write_text("".join(json.dumps(row) + "\n" for row in rows[-KEEP_LINES // 2:]), encoding="utf-8")
    else:
        with path.open("a", encoding="utf-8") as handle:
            handle.write(json.dumps(rows[-1]) + "\n")


def median_stages(rows: list[dict]) -> list[dict]:
    """The median of each step's last runs, leaving out steps too short to budget."""
    stages = []
    for step in sorted({row["step"] for row in rows}):
        recent = [row["seconds"] for row in rows if row["step"] == step][-WINDOW:]
        seconds = statistics.median(recent)
        if seconds >= SHORTEST_BUDGETED_SECONDS:
            stages.append({"leg": step, "seconds": seconds, "source": f"median of the last {len(recent)} passing runs"})
    return stages


def report(rows: list[dict], testbetter: Path) -> None:
    budgets = Path(git("--show-toplevel")) / "scripts/test-time-budgets.json"
    if not budgets.is_file() or not (testbetter / "src/testbetter/cli.py").is_file():
        print("gate.budget skipped: no budgets file or no testbetter checkout", file=sys.stderr)
        return
    budgeted = json.loads(budgets.read_text(encoding="utf-8"))["legs"]
    commit = git("HEAD")
    latest = {row["step"]: row["seconds"] for row in rows if row["commit"] == commit
              and row["step"] in budgeted and time.time() - row["at"] < REPORT_AGE_SECONDS}
    with tempfile.TemporaryDirectory(prefix="wilted-gate-budget-") as temporary:
        stages = Path(temporary) / "stages.json"
        stages.write_text(json.dumps([{"leg": step, "seconds": seconds, "source": "this run"}
                                      for step, seconds in latest.items()]), encoding="utf-8")
        result = subprocess.run(
            [sys.executable, "-B", "-m", "testbetter.cli", "budget", "check", "--advisory",
             "--budgets", str(budgets), "--stages", str(stages)],
            capture_output=True, text=True, timeout=60, cwd=temporary,
            env=os.environ | {"PYTHONPATH": str(testbetter / "src")})
    for line in (result.stdout if result.returncode == 0 else result.stderr).splitlines():
        print(f"gate.budget {line}", file=sys.stderr)


def main(arguments: list[str]) -> int:
    try:
        common = Path(git("--path-format=absolute", "--git-common-dir"))
        path = common / "wilted-gate-timings.jsonl"
        if len(arguments) == 3 and arguments[0] == "record" and re.fullmatch(r"[a-z0-9-]+", arguments[1]):
            record(path, arguments[1], float(arguments[2]))
        elif arguments == ["stages"]:
            print(json.dumps(median_stages(load(path)), indent=2))
        elif arguments == ["report"]:
            report(load(path), Path(os.environ.get("TESTBETTER_HOME") or common.parent.parent / "testbetter"))
        else:
            print("usage: gate-timings.py record <step> <seconds> | stages | report", file=sys.stderr)
            return 64
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(f"gate-timings: {error}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
