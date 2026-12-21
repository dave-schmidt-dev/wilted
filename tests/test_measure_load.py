#!/usr/bin/env python3
"""Tests for scripts/measure-load.py (read-only process-tree sampler)."""

from __future__ import annotations

import argparse
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "measure-load.py"
# Hang guard only; the suite runs beside heavy parallel load.
HANG_GUARD_SECONDS = 120

spec = importlib.util.spec_from_file_location("measure_load", SCRIPT)
ml = importlib.util.module_from_spec(spec)
sys.modules["measure_load"] = ml
spec.loader.exec_module(ml)

PS_TABLE = """\
  100     1   1000 Ss   /usr/bin/root
  101   100   2000 S    child
  102   101   3000 R+   grandchild
  200     1   9000 S    unrelated
  300   100      0 Z    exited-child
"""


class ParserTests(unittest.TestCase):
    def test_swap(self) -> None:
        text = "total = 2048.00M  used = 1024.50M  free = 1023.50M  (encrypted)"
        self.assertEqual(ml.parse_swap_used(text), int(1024.5 * 1024**2))
        self.assertEqual(ml.parse_swap_used("used = 1.5G"), int(1.5 * 1024**3))
        self.assertIsNone(ml.parse_swap_used("garbage"))

    def test_pressure(self) -> None:
        self.assertEqual(ml.parse_pressure("1\n"), "normal")
        self.assertEqual(ml.parse_pressure("2"), "warning")
        self.assertEqual(ml.parse_pressure("4"), "critical")
        self.assertIsNone(ml.parse_pressure("3"))
        self.assertIsNone(ml.parse_pressure("x"))

    def test_thermal_with_and_without_warnings(self) -> None:
        clean = "Note: No thermal warning level has been recorded\nCPU_Speed_Limit = 100\n"
        got = ml.parse_thermal(clean)
        self.assertEqual(got["cpu_speed_limit"], 100)
        self.assertEqual(len(got["warnings"]), 1)
        none = ml.parse_thermal("CPU_Speed_Limit = 70\n")
        self.assertEqual(none, {"cpu_speed_limit": 70, "warnings": []})
        self.assertIsNone(ml.parse_thermal("")["cpu_speed_limit"])


class TreeTests(unittest.TestCase):
    def test_tree_aggregation(self) -> None:
        table = ml.parse_ps(PS_TABLE)
        pids = ml.tree_pids(table, 100)
        self.assertEqual(pids, {100, 101, 102})
        self.assertEqual(sum(table[p][1] for p in pids), 6000 * 1024)
        self.assertEqual(ml.tree_pids(table, 999), set())

    def test_zombie_is_not_alive(self) -> None:
        table = ml.parse_ps(PS_TABLE + "  400     1      0 Z    zombie-root\n")
        self.assertNotIn(300, table)
        self.assertEqual(ml.tree_pids(table, 400), set())

    def test_find_by_name_uses_basename(self) -> None:
        table = ml.parse_ps(PS_TABLE)
        self.assertEqual(ml.find_by_name(table, "root"), 100)
        self.assertIsNone(ml.find_by_name(table, "usr"))

    def test_gap(self) -> None:
        self.assertIsNone(ml.gap_seconds(5.0, 5.0))
        self.assertIsNone(ml.gap_seconds(4.0, 5.0))
        self.assertEqual(ml.gap_seconds(12.5, 5.0), 7.5)


class SampleTests(unittest.TestCase):
    @staticmethod
    def fake(outputs: dict[str, object]):
        def run_probe(argv: list[str]) -> str:
            value = outputs[argv[0]]
            if isinstance(value, Exception):
                raise value
            return str(value)

        return run_probe

    def test_failed_and_timed_out_probes_record_null_and_errors(self) -> None:
        fake = self.fake(
            {
                "sysctl": subprocess.TimeoutExpired(["sysctl"], 1),
                "pmset": OSError("boom"),
            }
        )
        sample = ml.take_sample(fake, 100, ml.parse_ps(PS_TABLE))
        self.assertIsNone(sample["swap_used_bytes"])
        self.assertIsNone(sample["pressure"])
        self.assertIsNone(sample["cpu_speed_limit"])
        self.assertEqual(sample["tree_pids"], 3)
        self.assertEqual(len(sample["errors"]), 3)

    def test_good_sample_and_summary(self) -> None:
        fake = self.fake({"sysctl": "1", "pmset": "CPU_Speed_Limit = 80\n"})
        sample = ml.take_sample(fake, 100, ml.parse_ps(PS_TABLE))
        self.assertEqual(sample["pressure"], "normal")
        self.assertEqual(sample["cpu_speed_limit"], 80)
        self.assertEqual(sample["errors"], [])
        worse = dict(sample, pressure="critical", cpu_speed_limit=50, gap_seconds=3.0)
        summary = ml.summarize([sample, worse], 1.5)
        self.assertEqual(summary["worst_pressure"], "critical")
        self.assertEqual(summary["min_cpu_speed_limit"], 50)
        self.assertEqual(summary["max_gap_seconds"], 3.0)
        self.assertEqual(summary["samples"], 2)
        self.assertEqual(summary["root_exit_seconds"], 1.5)

    def test_run_stops_on_duration_and_missing_root(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "o.jsonl"
            args = argparse.Namespace(
                root_pid=100, process_name=None, interval=0.01, duration=0.001, out=out
            )
            fake = self.fake({"ps": PS_TABLE, "sysctl": "1", "pmset": ""})
            self.assertEqual(ml.run(args, run_probe=fake, sleep=lambda _s: None), 0)
            lines = out.read_text().splitlines()
            self.assertIn("summary", json.loads(lines[-1]))
            args.root_pid = 999
            self.assertEqual(ml.run(args, run_probe=fake, sleep=lambda _s: None), 1)


class CliTests(unittest.TestCase):
    def test_usage_errors_exit_2(self) -> None:
        for argv in ([], ["--root-pid", "1"], ["--root-pid", "1", "--out", "x", "--interval", "0"]):
            self.assertEqual(ml.main(argv), 2, argv)

    def test_end_to_end_real_child(self) -> None:
        # Not reaped until the sampler returns: its exited zombie must count as gone.
        child = subprocess.Popen(["sleep", "2"])
        try:
            with tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "load.jsonl"
                result = subprocess.run(
                    [sys.executable, str(SCRIPT), "--root-pid", str(child.pid),
                     "--interval", "0.5", "--out", str(out)],
                    capture_output=True, text=True, timeout=HANG_GUARD_SECONDS,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                lines = [json.loads(x) for x in out.read_text().splitlines()]
                self.assertGreaterEqual(len(lines), 2)
                self.assertEqual(lines[0]["root_pid"], child.pid)
                self.assertIn("tree_rss_bytes", lines[0])
                summary = lines[-1]["summary"]
                self.assertEqual(summary["samples"], len(lines) - 1)
                self.assertIsNotNone(summary["root_exit_seconds"])
                self.assertIn("summary", json.loads(result.stdout))
        finally:
            child.kill()
            child.wait()


if __name__ == "__main__":
    unittest.main()
