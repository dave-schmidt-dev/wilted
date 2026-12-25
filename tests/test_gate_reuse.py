"""A reused result must match every input, and timing history must only ever warn."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts/reusable-check.py"
TIMINGS = ROOT / "scripts/gate-timings.py"


class GateReuseTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix="wilted-gate-reuse-")
        self.addCleanup(temporary.cleanup)
        self.repo = Path(temporary.name).resolve() / "repo"
        (self.repo / "inputs/nested").mkdir(parents=True)
        (self.repo / "inputs/a.py").write_text("one", encoding="utf-8")
        (self.repo / "inputs/nested/b.py").write_text("two", encoding="utf-8")
        self.environment = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
        for arguments in (["init", "-q"], ["-c", "user.name=t", "-c", "user.email=t@example.test",
                                           "-c", "core.hooksPath=/dev/null", "commit", "-q", "--allow-empty", "-m", "x"]):
            subprocess.run(["git", *arguments], cwd=self.repo, env=self.environment, check=True)

    def run_script(self, script: Path, *arguments: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run([sys.executable, str(script), *arguments], cwd=cwd or self.repo,
                              env=self.environment, capture_output=True, text=True, timeout=60, check=False)

    def key(self, *values: str) -> str:
        options = [part for value in (values or ("tool=1",)) for part in ("--value", value)]
        result = self.run_script(CHECK, "key", *options, "inputs")
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def fresh(self, key: str, check: str = "slow-check") -> bool:
        return self.run_script(CHECK, "fresh", check, key).returncode == 0

    def test_every_kind_of_input_change_needs_a_new_run(self) -> None:
        key = self.key()
        self.assertFalse(self.fresh(key), "nothing has passed yet")
        self.assertEqual(self.run_script(CHECK, "record", "slow-check", key).returncode, 0)
        self.assertTrue(self.fresh(key))
        self.assertEqual(self.key(), key, "the key is stable")
        self.assertFalse(self.fresh(key, "other-check"))
        self.assertNotEqual(self.key("tool=2"), key)

        nested = self.repo / "inputs/nested/b.py"
        nested.write_text("changed", encoding="utf-8")
        self.assertNotEqual(self.key(), key, "edited")
        nested.write_text("two", encoding="utf-8")
        self.assertEqual(self.key(), key)
        nested.rename(nested.with_name("c.py"))
        self.assertNotEqual(self.key(), key, "renamed")
        nested.with_name("c.py").rename(nested)
        (self.repo / "inputs/new.py").write_text("", encoding="utf-8")
        self.assertNotEqual(self.key(), key, "added")
        (self.repo / "inputs/new.py").unlink()
        nested.unlink()
        self.assertNotEqual(self.key(), key, "removed")

    def test_old_damaged_or_foreign_records_never_count(self) -> None:
        key = self.key()
        self.run_script(CHECK, "record", "slow-check", key)
        path = self.repo / f".git/wilted-reusable-checks/slow-check/{key}.json"
        good = json.loads(path.read_text(encoding="utf-8"))
        now = time.time()
        for damaged in (dict(good, passedAt=now - 15 * 86400), dict(good, passedAt=now + 3600),
                        dict(good, key="0" * 64), dict(good, check="other"), {}, []):
            path.write_text(json.dumps(damaged), encoding="utf-8")
            self.assertFalse(self.fresh(key), damaged)
        path.write_text("{", encoding="utf-8")
        self.assertFalse(self.fresh(key))
        path.write_text(json.dumps(good), encoding="utf-8")
        self.assertTrue(self.fresh(key))
        self.assertNotEqual(self.run_script(CHECK, "fresh", "slow-check", key, cwd=self.repo.parent).returncode, 0)

    def test_unusable_inputs_give_no_key(self) -> None:
        (self.repo / "empty").mkdir()
        (self.repo / "link").symlink_to("inputs")
        for arguments in (["missing"], ["empty"], ["link"], ["--value", "tool=", "inputs"], ["--value", "tool", "inputs"]):
            result = self.run_script(CHECK, "key", *arguments)
            self.assertNotEqual(result.returncode, 0, arguments)
            self.assertEqual(result.stdout, "", arguments)

    def test_the_large_cloud_check_keeps_its_inputs_and_its_full_run(self) -> None:
        source = (ROOT / "tests/test-cloud-server.sh").read_text(encoding="utf-8")
        block = source[source.index("# Large-file check"):]
        self.assertIn('"$transcribe_context" "$repo_root/Server/tests" "${BASH_SOURCE[0]}"', block)
        for value in ("ffmpeg=", "containers=", "WILTED_CLOUD_LARGE_FRESH"):
            self.assertIn(value, block)
        self.assertLess(block.index("cloud-server.large.passed"), block.index("record cloud-large"))

    def test_validate_never_leaves_the_large_cloud_check_undone(self) -> None:
        recipes = (ROOT / "Makefile").read_text(encoding="utf-8").splitlines()
        later = [line for line in recipes if "WILTED_CLOUD_LARGE_LATER=1" in line]
        here = [line for line in recipes if "WILTED_CLOUD_LARGE_HERE=1" in line]
        self.assertEqual((len(later), len(here)), (1, 1))
        self.assertIn("scripts/test-phase0.sh", later[0])
        self.assertIn("scripts/verify-once-gate.sh headless", here[0])
        gate = (ROOT / "scripts/verify-once-gate.sh").read_text(encoding="utf-8")
        self.assertIn("tests/test-cloud-server.sh --large-only || failed+=(cloud-large)", gate)

    def test_a_step_that_gets_much_slower_is_reported_and_never_fails(self) -> None:
        def record(seconds: float) -> None:
            self.assertEqual(self.run_script(TIMINGS, "record", "mac-tests", str(seconds)).returncode, 0)

        for seconds in (280, 295, 270):
            record(seconds)
        self.assertEqual(self.run_script(TIMINGS, "report").stderr, "")
        record(809)
        report = self.run_script(TIMINGS, "report")
        self.assertEqual((report.returncode, report.stderr), (0, "gate.slower step=mac-tests seconds=809 usual=280\n"))
        record(805)
        self.assertEqual(self.run_script(TIMINGS, "report").stderr.count("usual=280"), 2,
                         "slow runs do not become the new normal")
        for seconds in (1, 1, 1, 9):
            self.run_script(TIMINGS, "record", "short-step", str(seconds))
        self.assertNotIn("short-step", self.run_script(TIMINGS, "report").stderr)


if __name__ == "__main__":
    unittest.main()
