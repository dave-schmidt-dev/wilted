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
COMMON = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--path-format=absolute", "--git-common-dir"],
                        capture_output=True, text=True, check=True).stdout.strip()
TESTBETTER = Path(COMMON).parent.parent / "testbetter"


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

    def budget_for(self, step: str, seconds: float) -> None:
        (self.repo / "scripts").mkdir(exist_ok=True)
        (self.repo / "scripts/test-time-budgets.json").write_text(json.dumps(
            {"tolerance": 0.25, "legs": {step: {"seconds": seconds, "source": "test"}}}), encoding="utf-8")

    def test_a_missing_testbetter_is_named_and_never_fails(self) -> None:
        self.budget_for("mac-tests", 397)
        self.environment["TESTBETTER_HOME"] = str(self.repo / "absent")
        report = self.run_script(TIMINGS, "report")
        self.assertEqual((report.returncode, report.stdout), (0, ""))
        self.assertIn("gate.budget skipped", report.stderr)

    @unittest.skipUnless((TESTBETTER / "src/testbetter/cli.py").is_file(), "needs the testbetter checkout")
    def test_a_step_over_its_budget_is_named_and_never_fails(self) -> None:
        self.budget_for("mac-tests", 397)
        self.environment["TESTBETTER_HOME"] = str(TESTBETTER)
        self.run_script(TIMINGS, "record", "mac-tests", "402")
        self.assertIn("0 over, 1 within", self.run_script(TIMINGS, "report").stderr)
        self.run_script(TIMINGS, "record", "mac-tests", "1100")
        report = self.run_script(TIMINGS, "report")
        self.assertEqual(report.returncode, 0)
        self.assertIn("gate.budget mac-tests: budget 397s, measured 1100s", report.stderr)

    def test_the_stages_leave_out_steps_too_short_to_budget(self) -> None:
        for step, seconds in (("mac-tests", 390), ("mac-tests", 400), ("mac-tests", 410), ("short-step", 2)):
            self.run_script(TIMINGS, "record", step, str(seconds))
        stages = json.loads(self.run_script(TIMINGS, "stages").stdout)
        self.assertEqual([(stage["leg"], stage["seconds"]) for stage in stages], [("mac-tests", 400)])

    def test_the_slow_steps_have_a_budget(self) -> None:
        legs = json.loads((ROOT / "scripts/test-time-budgets.json").read_text(encoding="utf-8"))["legs"]
        self.assertLessEqual({"macos-unit-tests", "ios-pixel-snapshot-tests", "ios-unit-tests", "cloud-large"}, set(legs))


if __name__ == "__main__":
    unittest.main()
