"""Tests for the fixed offline pilot evaluator."""

from __future__ import annotations

import ast
import contextlib
import copy
import io
import json
import socket
import subprocess
import urllib.request
import unittest
from pathlib import Path
from unittest.mock import patch

from Server import deploy


ROOT = Path(__file__).resolve().parents[2]


class OfflinePilotEvaluatorTests(unittest.TestCase):
    def test_only_the_exact_inert_template_matches_the_fixed_inventory(self) -> None:
        template_path = ROOT / "Server" / "pilot-template.json"
        template = json.loads(template_path.read_text(encoding="utf-8"))
        self.assertEqual(template, deploy.SIMULATED_INVENTORY)
        self.assertFalse(template["enabled"])
        self.assertEqual(template["cost_ceiling"]["independent_proof"], "missing")
        self.assertEqual(template["old_binary_copied_store_downgrade_proof"], "missing")
        self.assertEqual(template["separate_owner_permission"], "missing")
        self.assertEqual(template["worker"]["built_image_digest"], "missing")

    def test_valid_fixed_inventory_passes_simulation_but_blocks_live_pilot(self) -> None:
        result = deploy.evaluate_inventory(copy.deepcopy(deploy.SIMULATED_INVENTORY))
        self.assertTrue(result.simulation_passed)
        self.assertIn("independent proof of the aggregate gross cost ceiling is missing", result.live_blockers)
        self.assertIn("old-binary copied-store downgrade proof is missing", result.live_blockers)
        self.assertIn("separate owner permission is missing", result.live_blockers)
        self.assertIn("this offline evaluator can never authorize live actions", result.live_blockers)
        self.assertFalse(any("cellular" in blocker.lower() for blocker in result.live_blockers))

    def test_incomplete_invalid_unknown_and_claimed_proof_inputs_are_denied(self) -> None:
        variants = []
        incomplete = copy.deepcopy(deploy.SIMULATED_INVENTORY)
        del incomplete["worker"]
        variants.append(incomplete)

        unknown = copy.deepcopy(deploy.SIMULATED_INVENTORY)
        unknown["deploy"] = True
        variants.append(unknown)

        invalid = copy.deepcopy(deploy.SIMULATED_INVENTORY)
        invalid["worker"]["count"] = 2
        variants.append(invalid)

        budget_recovery_disabled = copy.deepcopy(deploy.SIMULATED_INVENTORY)
        budget_recovery_disabled["shutdown"]["stop_admission_on_budget_fault"] = False
        variants.append(budget_recovery_disabled)

        recovery_fencing_disabled = copy.deepcopy(deploy.SIMULATED_INVENTORY)
        recovery_fencing_disabled["shutdown"]["stop_admission_on_recovery_fault"] = False
        variants.append(recovery_fencing_disabled)

        claimed_proof = copy.deepcopy(deploy.SIMULATED_INVENTORY)
        claimed_proof["cost_ceiling"]["independent_proof"] = "verified"
        variants.append(claimed_proof)

        with self.subTest("non-object"):
            with self.assertRaises(deploy.InventoryDenied):
                deploy.evaluate_inventory(["free-form", "payload"])
        for index, inventory in enumerate(variants):
            with self.subTest(index=index), self.assertRaises(deploy.InventoryDenied):
                deploy.evaluate_inventory(inventory)

    def test_cli_has_no_input_flags_and_rejects_payloads(self) -> None:
        stderr = io.StringIO()
        with patch.object(Path, "read_text", side_effect=AssertionError("flags must not read a template")):
            with contextlib.redirect_stderr(stderr):
                self.assertEqual(deploy.main(["--deploy"]), 2)
                self.assertEqual(deploy.main(["--inventory", '{"project":"real"}']), 2)
        self.assertIn("accepts no arguments or payloads", stderr.getvalue())

    def test_dry_run_reads_only_fixed_template_and_uses_no_network_or_subprocess(self) -> None:
        before = copy.deepcopy(deploy.SIMULATED_INVENTORY)
        stdout = io.StringIO()
        real_read_text = Path.read_text
        read_paths: list[Path] = []

        def read_fixed_template(path: Path, *args: object, **kwargs: object) -> str:
            if path != deploy._TEMPLATE_PATH:
                raise AssertionError("unexpected file access")
            read_paths.append(path)
            return real_read_text(path, *args, **kwargs)

        with (
            patch("builtins.open", side_effect=AssertionError("unexpected file access")) as file_open,
            patch.object(Path, "read_text", read_fixed_template),
            patch.object(socket, "socket", side_effect=AssertionError("unexpected network")) as socket_open,
            patch.object(urllib.request, "urlopen", side_effect=AssertionError("unexpected network")) as urlopen,
            patch.object(subprocess, "run", side_effect=AssertionError("unexpected subprocess")) as run,
            patch.object(subprocess, "Popen", side_effect=AssertionError("unexpected subprocess")) as popen,
            contextlib.redirect_stdout(stdout),
        ):
            self.assertEqual(deploy.main([]), 0)

        self.assertEqual(deploy.SIMULATED_INVENTORY, before)
        self.assertIn("SIMULATION: PASS", stdout.getvalue())
        self.assertIn(
            "api=Cloud Run API (private) job=Cloud Run Jobs tasks=1 concurrency=1 "
            "scheduler=hourly-disabled storage=private-uniform-public-access-prevented-generation-checked",
            stdout.getvalue(),
        )
        self.assertIn(
            "INVENTORY: region=us-central1 workers=1 platform=linux/amd64 lifetime=20m max-attempts=2 "
            "aggregate-gross-ceiling=$10 proof=missing",
            stdout.getvalue(),
        )
        self.assertIn("LIVE PILOT: BLOCKED", stdout.getvalue())
        self.assertIn(
            "FUTURE ACCEPTANCE: a real iPhone cellular check runs only inside an already approved pilot. "
            "It does not authorize a new pilot or broader rollout.",
            stdout.getvalue(),
        )
        self.assertNotIn("BLOCKER: real iPhone cellular", stdout.getvalue())
        for blocker in (
            "independent proof of the aggregate gross cost ceiling is missing",
            "built worker image digest is missing",
            "old-binary copied-store downgrade proof is missing",
            "separate owner permission is missing",
            "this offline evaluator can never authorize live actions",
        ):
            self.assertIn(f"BLOCKER: {blocker}", stdout.getvalue())
        self.assertIn("No live action is available", stdout.getvalue())
        self.assertEqual(read_paths, [deploy._TEMPLATE_PATH])
        file_open.assert_not_called()
        socket_open.assert_not_called()
        urlopen.assert_not_called()
        run.assert_not_called()
        popen.assert_not_called()

    def test_cli_denies_malformed_duplicate_unknown_and_mismatched_templates(self) -> None:
        valid = json.loads(deploy._TEMPLATE_PATH.read_text(encoding="utf-8"))
        unknown = copy.deepcopy(valid)
        unknown["owner-secret-fixture-marker"] = "do not echo"
        mismatched = copy.deepcopy(valid)
        mismatched["enabled"] = True
        cases = (
            "{malformed",
            '{"mode":"offline-simulation-only","mode":"changed"}',
            json.dumps(unknown),
            json.dumps(mismatched),
            "{" + '"oversized":' + "9" * 5000 + "}",
            "[" * 1500 + "0" + "]" * 1500,
        )
        for template_text in cases:
            stderr = io.StringIO()
            with patch.object(Path, "read_text", return_value=template_text), contextlib.redirect_stderr(stderr):
                self.assertEqual(deploy.main([]), 1)
            self.assertIn("fixed pilot template is malformed, incomplete, or outside policy", stderr.getvalue())
            self.assertNotIn(template_text, stderr.getvalue())
            self.assertNotIn("owner-secret-fixture-marker", stderr.getvalue())

    def test_operator_module_has_no_external_clients_or_io_imports(self) -> None:
        tree = ast.parse((ROOT / "Server" / "deploy.py").read_text(encoding="utf-8"))
        forbidden = {"boto3", "botocore", "google", "http", "os", "requests", "socket", "subprocess", "urllib"}
        imported = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                imported.update(alias.name.split(".", 1)[0] for alias in node.names)
            elif isinstance(node, ast.ImportFrom) and node.module:
                imported.add(node.module.split(".", 1)[0])
        self.assertFalse(imported & forbidden, imported & forbidden)


if __name__ == "__main__":
    unittest.main()
