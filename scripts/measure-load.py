#!/usr/bin/env python3
"""Read-only load sampler for a process tree.

Records tree memory, swap, memory pressure and thermal state to a JSONL file
so a long playback run can be judged afterwards. It only reads: it never
signals, throttles or changes any process.
"""

from __future__ import annotations

import argparse
import json
import re
import signal
import subprocess
import sys
import time
from collections.abc import Callable
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

PS_ARGV = ["ps", "-axo", "pid=,ppid=,rss=,stat=,comm="]
SWAP_ARGV = ["sysctl", "-n", "vm.swapusage"]
PRESSURE_ARGV = ["sysctl", "-n", "kern.memorystatus_vm_pressure_level"]
THERMAL_ARGV = ["pmset", "-g", "therm"]
PROBE_TIMEOUT_SECONDS = 10.0

PRESSURE_NAMES = {1: "normal", 2: "warning", 4: "critical"}
PRESSURE_RANK = {"normal": 1, "warning": 2, "critical": 3}
_UNITS = {"K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4}

RunProbe = Callable[[list[str]], str]


def default_run_probe(argv: list[str], timeout: float = PROBE_TIMEOUT_SECONDS) -> str:
    """Run a read-only probe command and return its stdout.

    Args:
        argv: Command and arguments.
        timeout: Seconds before the probe is abandoned.

    Raises:
        subprocess.TimeoutExpired: The probe ran too long.
        subprocess.CalledProcessError: The probe exited non-zero.
        OSError: The command could not start.
    """
    result = subprocess.run(
        argv, capture_output=True, text=True, timeout=timeout, check=True
    )
    return result.stdout


def parse_swap_used(text: str) -> int | None:
    """Return swap used in bytes from `sysctl -n vm.swapusage` output."""
    match = re.search(r"\bused\s*=\s*([0-9.]+)\s*([KMGT])", text)
    if not match:
        return None
    return int(float(match.group(1)) * _UNITS[match.group(2)])


def parse_pressure(text: str) -> str | None:
    """Map the kernel pressure level (1, 2, 4) to a name; None if unknown."""
    try:
        level = int(text.strip())
    except ValueError:
        return None
    return PRESSURE_NAMES.get(level)


def parse_thermal(text: str) -> dict[str, Any]:
    """Parse `pmset -g therm` into speed limit and warning text.

    Returns:
        Dict with `cpu_speed_limit` (int or None) and `warnings` (list of
        raw lines mentioning a thermal level or warning).
    """
    limit = None
    warnings: list[str] = []
    for line in text.splitlines():
        stripped = line.strip()
        match = re.match(r"CPU_Speed_Limit\s*=\s*(\d+)", stripped)
        if match:
            limit = int(match.group(1))
        elif re.search(r"thermal (warning )?level", stripped, re.IGNORECASE):
            warnings.append(stripped)
    return {"cpu_speed_limit": limit, "warnings": warnings}


def parse_ps(text: str) -> dict[int, tuple[int, int, str]]:
    """Parse ps output into {pid: (ppid, rss_bytes, comm)}; rss is KiB in ps.

    Zombies (state Z) are left out: an exited process that nobody has reaped yet
    stays in ps, and counting it would keep the sampler waiting for its root forever.
    """
    table: dict[int, tuple[int, int, str]] = {}
    for line in text.splitlines():
        parts = line.split(None, 4)
        if len(parts) < 5 or parts[3].startswith("Z"):
            continue
        try:
            pid, ppid, rss = int(parts[0]), int(parts[1]), int(parts[2])
        except ValueError:
            continue
        table[pid] = (ppid, rss * 1024, parts[4].strip())
    return table


def tree_pids(table: dict[int, tuple[int, int, str]], root: int) -> set[int]:
    """Return the root pid and all its descendants present in the table."""
    if root not in table:
        return set()
    children: dict[int, list[int]] = {}
    for pid, (ppid, _rss, _comm) in table.items():
        children.setdefault(ppid, []).append(pid)
    found, stack = {root}, [root]
    while stack:
        for child in children.get(stack.pop(), []):
            if child not in found:
                found.add(child)
                stack.append(child)
    return found


def find_by_name(table: dict[int, tuple[int, int, str]], name: str) -> int | None:
    """Return the lowest pid whose comm basename equals `name`, or None."""
    matches = [p for p, (_pp, _r, comm) in table.items() if comm.rsplit("/", 1)[-1] == name]
    return min(matches) if matches else None


def gap_seconds(elapsed_since_previous: float, interval: float) -> float | None:
    """Return the stall beyond the interval when positive, else None."""
    gap = elapsed_since_previous - interval
    return round(gap, 3) if gap > 0 else None


def _probe(
    run_probe: RunProbe, argv: list[str], parser: Callable[[str], Any], errors: list[str]
) -> Any:
    """Run one probe and parse it; record an error and return None on failure."""
    try:
        return parser(run_probe(argv))
    except Exception as exc:  # noqa: BLE001 - a failed probe must never stop sampling
        errors.append(f"{argv[0]}: {type(exc).__name__}: {exc}")
        return None


def take_sample(
    run_probe: RunProbe, root: int, table: dict[int, tuple[int, int, str]] | None
) -> dict[str, Any]:
    """Collect one sample for the tree under `root` (table may be None on failure)."""
    errors: list[str] = []
    if table is None:
        errors.append("ps: probe failed")
    pids = tree_pids(table, root) if table is not None else set()
    thermal = _probe(run_probe, THERMAL_ARGV, parse_thermal, errors)
    sample: dict[str, Any] = {
        "time": datetime.now(timezone.utc).isoformat(),
        "root_pid": root,
        "tree_pids": len(pids) if table is not None else None,
        "tree_rss_bytes": sum(table[p][1] for p in pids) if table is not None else None,
        "swap_used_bytes": _probe(run_probe, SWAP_ARGV, parse_swap_used, errors),
        "pressure": _probe(run_probe, PRESSURE_ARGV, parse_pressure, errors),
        "cpu_speed_limit": thermal["cpu_speed_limit"] if thermal else None,
        "thermal_warnings": thermal["warnings"] if thermal else None,
    }
    sample["errors"] = errors
    return sample


def summarize(samples: list[dict[str, Any]], root_exit_seconds: float | None) -> dict[str, Any]:
    """Build the end-of-run summary from the samples."""

    def values(key: str) -> list[Any]:
        return [s[key] for s in samples if s.get(key) is not None]

    pressures = values("pressure")
    limits = values("cpu_speed_limit")
    return {
        "samples": len(samples),
        "peak_tree_rss_bytes": max(values("tree_rss_bytes"), default=None),
        "peak_swap_used_bytes": max(values("swap_used_bytes"), default=None),
        "worst_pressure": max(pressures, key=lambda p: PRESSURE_RANK[p], default=None),
        "min_cpu_speed_limit": min(limits, default=None),
        "max_gap_seconds": max(values("gap_seconds"), default=None),
        "root_exit_seconds": root_exit_seconds,
    }


def run(
    args: argparse.Namespace,
    run_probe: RunProbe = default_run_probe,
    sleep: Callable[[float], None] = time.sleep,
    stop_flag: Callable[[], bool] = lambda: False,
) -> int:
    """Sample until the root exits, the duration ends or a stop is requested."""
    try:
        table = parse_ps(run_probe(PS_ARGV))
    except Exception as exc:  # noqa: BLE001
        print(f"measure-load: ps failed: {exc}", file=sys.stderr)
        return 1
    root = args.root_pid if args.root_pid is not None else find_by_name(table, args.process_name)
    if root is None or root not in table:
        print("measure-load: root process not found", file=sys.stderr)
        return 1
    samples: list[dict[str, Any]] = []
    root_exit: float | None = None
    start = previous = time.monotonic()
    with open(args.out, "w", encoding="utf-8") as out:
        while not stop_flag():
            now = time.monotonic()
            if table is not None and root not in table:
                root_exit = round(now - start, 3)
                break
            sample = take_sample(run_probe, root, table)
            sample["elapsed_seconds"] = round(now - start, 3)
            sample["gap_seconds"] = gap_seconds(now - previous, args.interval) if samples else None
            previous = now
            samples.append(sample)
            out.write(json.dumps(sample) + "\n")
            out.flush()
            if args.duration is not None and now - start >= args.duration:
                break
            sleep(args.interval)
            try:
                table = parse_ps(run_probe(PS_ARGV))
            except Exception:  # noqa: BLE001
                table = None
        summary = summarize(samples, root_exit)
        out.write(json.dumps({"summary": summary}) + "\n")
    print(json.dumps({"summary": summary}))
    return 0


def build_parser() -> argparse.ArgumentParser:
    """Return the CLI parser."""
    parser = argparse.ArgumentParser(description="Read-only process-tree load sampler.")
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--root-pid", type=int)
    target.add_argument("--process-name")
    parser.add_argument("--interval", type=float, default=5.0)
    parser.add_argument("--duration", type=float, default=None)
    parser.add_argument("--out", type=Path, required=True)
    return parser


def main(argv: list[str] | None = None) -> int:
    """CLI entry point. Exit 0 ok, 2 usage error, 1 root not found."""
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 2 if exc.code not in (0, None) else 0
    if args.interval <= 0 or (args.duration is not None and args.duration <= 0):
        print("measure-load: --interval and --duration must be > 0", file=sys.stderr)
        return 2
    stopped = {"flag": False}

    def request_stop(_signum: int, _frame: Any) -> None:
        stopped["flag"] = True

    signal.signal(signal.SIGINT, request_stop)
    signal.signal(signal.SIGTERM, request_stop)
    return run(args, stop_flag=lambda: stopped["flag"])


if __name__ == "__main__":
    sys.exit(main())
