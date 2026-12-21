#!/usr/bin/env python3
"""Tests for scripts/setup-footprint.py using synthetic trees only."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "setup-footprint.py"


def write(path: Path, size: int, executable: bool = False) -> Path:
    """Create a file of ``size`` bytes, making parents."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"x" * size)
    if executable:
        path.chmod(0o755)
    return path


class SetupFootprintTests(unittest.TestCase):
    """End-to-end runs of the CLI against temp trees."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        self.app = self.root / "Wilted.app"
        write(self.app / "Contents/Resources/Worker/x.py", 100)
        write(self.app / "Contents/Resources/Other/y.txt", 7)
        write(self.app / "Contents/MacOS/ffmpeg", 300, executable=True)
        checkout = self.root / "checkout"
        (checkout / ".git").mkdir(parents=True)
        real = write(checkout / "py/python3.11", 50, executable=True)
        self.venv = self.root / "venv"
        (self.venv / "bin").mkdir(parents=True)
        (self.venv / "bin/python3").symlink_to(real)
        write(self.venv / "lib/a.bin", 1000)
        self.model = write(self.root / "models/m1/w.bin", 4000).parent
        self.model2 = write(self.root / "models/m2/w.bin", 9000).parent
        self.bin = self.root / "bin"
        write(self.bin / "ffprobe", 20, executable=True)

    def run_cli(self, *args: str, app: Path | None = None) -> tuple[subprocess.CompletedProcess[str], dict | None]:
        """Run the script with PATH limited to the temp bin dir."""
        out = self.root / "out.json"
        env = {**os.environ, "PATH": str(self.bin)}
        cmd = [sys.executable, str(SCRIPT), "--app", str(app or self.app),
               "--runtime-venv", str(self.venv), "--json", str(out), *args]
        proc = subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)
        data = json.loads(out.read_text()) if out.exists() else None
        return proc, data

    @staticmethod
    def by_name(data: dict) -> dict[str, dict]:
        return {row["name"]: row for row in data["components"]}

    def test_kinds_and_bundle_parts(self) -> None:
        proc, data = self.run_cli("--model-dir", str(self.model), "--model-dir", str(self.root / "nope"))
        self.assertEqual(proc.returncode, 0, proc.stderr)
        rows = self.by_name(data)
        self.assertEqual(rows["app-bundle"]["kind"], "ships")
        self.assertEqual(rows["bundle:Resources/Worker"]["kind"], "ships")
        self.assertEqual(rows["bundle:Resources/Worker"]["files"], 1)
        self.assertNotIn("bundle:Resources/Other", rows)
        self.assertEqual(rows["bundle-tool:ffmpeg"]["kind"], "ships")
        self.assertEqual(rows["bundle-tool:ffmpeg"]["apparent_bytes"], 300)
        self.assertEqual(rows["runtime-venv"]["kind"], "external")
        self.assertEqual(rows["media-tool:ffprobe"]["kind"], "external")
        self.assertEqual(rows["media-tool:ffmpeg"]["kind"], "missing")
        self.assertEqual(rows["model-dir:m1"]["kind"], "external")
        self.assertEqual(rows["model-dir:nope"]["kind"], "missing")
        self.assertTrue(Path(rows["app-bundle"]["path"]).is_absolute())

    def test_byte_counts(self) -> None:
        _, data = self.run_cli()
        rows = self.by_name(data)
        self.assertEqual(rows["bundle:Resources/Worker"]["apparent_bytes"] >= 100, True)
        self.assertEqual(rows["media-tool:ffprobe"]["apparent_bytes"], 20)
        self.assertGreater(rows["app-bundle"]["allocated_bytes"], 0)
        self.assertEqual(rows["app-bundle"]["files"], 3)

    def test_checkout_flag(self) -> None:
        _, data = self.run_cli()
        venv = self.by_name(data)["runtime-venv"]
        self.assertTrue(venv["interpreter_in_source_checkout"])
        self.assertTrue(venv["interpreter"].endswith("py/python3.11"))

    def test_peak_estimate_uses_largest_model(self) -> None:
        _, data = self.run_cli("--model-dir", str(self.model), "--model-dir", str(self.model2))
        rows, summary = self.by_name(data), data["summary"]
        ships = rows["app-bundle"]["apparent_bytes"]
        external = sum(r["apparent_bytes"] for r in data["components"] if r["kind"] == "external")
        self.assertEqual(summary["total_ships_apparent_bytes"], ships)
        self.assertEqual(summary["total_external_apparent_bytes"], external)
        largest = rows["model-dir:m2"]["apparent_bytes"]
        self.assertGreater(largest, rows["model-dir:m1"]["apparent_bytes"])
        self.assertEqual(summary["peak_setup_apparent_bytes_estimate"], ships + external + largest)
        self.assertIn("estimate", summary["estimate_note"])

    def test_json_matches_text_and_missing_app_exits_1(self) -> None:
        proc, data = self.run_cli()
        self.assertIn("app-bundle", proc.stdout)
        self.assertIn("peak_setup_bytes_estimate", proc.stdout)
        self.assertIsNotNone(data)
        proc, data = self.run_cli(app=self.root / "Missing.app")
        self.assertEqual(proc.returncode, 1)
        self.assertEqual(self.by_name(data)["app-bundle"]["kind"], "missing")
        self.assertIn("app-bundle", proc.stdout)

    def test_usage_error_exits_2(self) -> None:
        proc = subprocess.run([sys.executable, str(SCRIPT), "--bogus"], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 2)

    def test_symlink_out_of_tree_not_followed(self) -> None:
        outside = write(self.root / "outside/huge.bin", 50000).parent
        (self.app / "Contents/Resources/Worker/link").symlink_to(outside)
        _, data = self.run_cli()
        worker = self.by_name(data)["bundle:Resources/Worker"]
        self.assertEqual(worker["files"], 2)  # x.py plus the symlink itself
        self.assertLess(worker["apparent_bytes"], 50000)

    def test_unreadable_directory_counted(self) -> None:
        if os.geteuid() == 0:
            self.skipTest("root can read everything")
        locked = self.app / "Contents/Resources/Worker/locked"
        locked.mkdir()
        locked.chmod(0)
        self.addCleanup(locked.chmod, 0o755)
        proc, data = self.run_cli()
        self.assertEqual(proc.returncode, 0)
        self.assertEqual(self.by_name(data)["bundle:Resources/Worker"]["unreadable"], 1)


if __name__ == "__main__":
    unittest.main()
