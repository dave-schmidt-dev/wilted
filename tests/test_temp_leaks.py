#!/usr/bin/env python3
"""Regression coverage for identity-set temporary-entry auditing."""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CHECKER = ROOT / "scripts" / "check-temp-leaks.py"
spec = importlib.util.spec_from_file_location("check_temp_leaks", CHECKER)
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class TempLeakChecks(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="temp-leak-check-")
        self.root = Path(self.temp.name)

    def tearDown(self) -> None:
        self.temp.cleanup()

    def save(self, name: str) -> Path:
        path = self.root / name
        module.write_snapshot(self.root, path)
        return path

    def test_new_entry_fails_even_when_baseline_shrinks(self) -> None:
        old = self.root / "wilted-old"
        old.mkdir()
        before = self.save("before.json")
        old.rmdir()
        (self.root / "wilted-new").mkdir()
        after = self.save("after.json")
        self.assertEqual(module.compare(before, after, "net-decrease"), 1)

    def headline_compare(self, label: str, running: bool) -> int:
        before = self.save("before.json")
        (self.root / "wilted-headline-ABC").mkdir()
        after = self.save("after.json")
        original = module.installed_app_running
        module.installed_app_running = lambda: running
        try:
            return module.compare(before, after, label)
        finally:
            module.installed_app_running = original

    def test_installed_app_headline_scratch_is_foreign_to_a_parent_audit(self) -> None:
        self.assertEqual(self.headline_compare("native-parent", True), 0)

    def test_headline_scratch_is_a_leak_when_the_installed_app_is_not_running(self) -> None:
        self.assertEqual(self.headline_compare("native-parent", False), 1)

    def test_headline_scratch_is_always_a_leak_in_a_leg_audit(self) -> None:
        self.assertEqual(self.headline_compare("native-leg-playback-tests", True), 1)

    def test_other_entries_still_leak_while_the_installed_app_runs(self) -> None:
        before = self.save("before.json")
        (self.root / "wilted-other").mkdir()
        after = self.save("after.json")
        original = module.installed_app_running
        module.installed_app_running = lambda: True
        try:
            self.assertEqual(module.compare(before, after, "native-parent"), 1)
        finally:
            module.installed_app_running = original

    def test_unchanged_baseline_passes(self) -> None:
        (self.root / "wilted-existing").mkdir()
        before = self.save("before.json")
        after = self.save("after.json")
        self.assertEqual(module.compare(before, after, "stable"), 0)

    def test_symlink_is_an_identity_and_never_followed(self) -> None:
        target = self.root / "outside"
        target.mkdir()
        before = self.save("before.json")
        os.symlink(target, self.root / "wilted-link")
        after = self.save("after.json")
        self.assertEqual(module.compare(before, after, "symlink"), 1)
        payload = json.loads(after.read_text())
        self.assertTrue(payload["entries"][0]["symlink"])

    def marked_root(self, name: str, pid: str, started: str) -> None:
        root = self.root / name
        root.mkdir()
        (root / module.OWNER_MARKER).write_text(f"pid={pid}\nstarted={started}\npath={root}\n")

    def test_live_neighbour_root_is_exempt_but_not_unmarked_dead_or_own(self) -> None:
        neighbour = subprocess.Popen(["sleep", "60"])
        self.addCleanup(neighbour.wait)
        self.addCleanup(neighbour.kill)
        started = subprocess.run(
            ["ps", "-o", "lstart=", "-p", str(neighbour.pid)], capture_output=True, text=True, check=True
        ).stdout
        own = str(os.getpid())
        before = self.save("before.json")
        self.marked_root("wilted-native-gate.neighb", str(neighbour.pid), started)
        after = self.save("after.json")
        self.assertEqual(module.compare(before, after, "parent", own), 0)
        # Without an owner pid the audit stays strict.
        self.assertEqual(module.compare(before, after, "parent"), 1)
        for name, pid, stamp in (
            ("wilted-unmarked", None, None),
            ("wilted-own.root", own, started),
            ("wilted-reused.pid", str(neighbour.pid), "Thu Jan  1 00:00:00 1970"),
        ):
            if pid is None:
                (self.root / name).mkdir()
            else:
                self.marked_root(name, pid, stamp)
            after = self.save("after.json")
            self.assertEqual(module.compare(before, after, "parent", own), 1, name)
            shutil.rmtree(self.root / name)

    def test_producer_swift_tests_use_the_owned_root_only(self) -> None:
        # A Producer fixture that asks FileManager/NSTemporaryDirectory directly writes
        # unmarked wilted-* dirs into the shared parent, failing every concurrent audit.
        tests = ROOT / "Producer" / "Tests" / "WiltedProducerTests"
        helper = "OwnedTestTemp.swift"
        offenders = [
            f"{path.name}:{number}"
            for path in sorted(tests.glob("*.swift")) if path.name != helper
            for number, line in enumerate(path.read_text().splitlines(), 1)
            if "FileManager.default.temporaryDirectory" in line or "NSTemporaryDirectory" in line
        ]
        self.assertEqual(offenders, [])
        self.assertIn("ScratchParent.url(", (ROOT / "Producer/Sources/WiltedProducer/LocalLibrary/LocalLibraryStore+Migration.swift").read_text())

    def test_producer_owned_root_marker_is_exempt_for_a_live_neighbour(self) -> None:
        neighbour = subprocess.Popen(["sleep", "60"])
        self.addCleanup(neighbour.wait)
        self.addCleanup(neighbour.kill)
        started = subprocess.run(
            ["ps", "-o", "lstart=", "-p", str(neighbour.pid)], capture_output=True, text=True, check=True
        ).stdout
        before = self.save("before.json")
        self.marked_root(f"wilted-producer-tests-{neighbour.pid}-ABCD", str(neighbour.pid), started)
        after = self.save("after.json")
        self.assertEqual(module.compare(before, after, "parent", str(os.getpid())), 0)

    def test_missing_root_fails_closed(self) -> None:
        with self.assertRaisesRegex(ValueError, "root-unverifiable"):
            module.snapshot(self.root / "missing")


if __name__ == "__main__":
    unittest.main()
