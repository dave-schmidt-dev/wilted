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
from unittest.mock import patch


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
            (self.root / "wilted-headline-ABC").rmdir()  # each case starts from the same baseline

    def test_headline_scratch_is_foreign_only_to_a_parent_audit_of_a_running_installed_app(self) -> None:
        # (audit label, installed app running, expected compare status)
        cases = (
            ("native-parent", True, 0),
            ("native-parent", False, 1),
            ("native-leg-playback-tests", True, 1),
        )
        for label, running, expected in cases:
            with self.subTest(label=label, running=running):
                self.assertEqual(self.headline_compare(label, running), expected)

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

    def xcode_case(self):
        """Use the same unittest cleanup lifecycle as the two fake Xcode suites."""
        spec = importlib.util.spec_from_file_location("fixture", ROOT / "tests/native_gate_xcode_fixture.py")
        assert spec and spec.loader
        fixture = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(fixture)

        class Case(fixture.XcodeFixture, unittest.TestCase):
            repository_root = ROOT

        case = Case()
        self.addCleanup(case.doCleanups)
        return case

    def test_xcode_fixture_releases_its_root_if_setup_fails(self) -> None:
        case = self.xcode_case()
        case.repository_root = self.root / "absent"
        with patch.dict(os.environ, TMPDIR=str(self.root)), self.assertRaises(FileNotFoundError):
            case.setUp()
        self.assertTrue(case.doCleanups())
        self.assertFalse(Path(case.temp.name).exists())

    def test_xcode_fixture_is_foreign_only_to_a_neighbouring_gate(self) -> None:
        case = self.xcode_case()
        before = self.save("before.json")
        with patch.dict(os.environ, TMPDIR=str(self.root)):
            case.setUp()
        owner = Path(case.temp.name).resolve()
        self.assertTrue((owner / module.OWNER_MARKER).is_file())
        self.assertEqual(module.owner(str(owner))["pid"], str(os.getpid()))
        # Some scheme tests deliberately replace or remove their own marker.
        (case.root / module.OWNER_MARKER).write_text("malformed")
        after = self.save("after.json")
        self.assertEqual(module.compare(before, after, "neighbour", str(os.getppid())), 0)
        self.assertEqual(module.compare(before, after, "own", str(os.getpid())), 1)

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

    def test_missing_root_fails_closed(self) -> None:
        with self.assertRaisesRegex(ValueError, "root-unverifiable"):
            module.snapshot(self.root / "missing")


if __name__ == "__main__":
    unittest.main()
