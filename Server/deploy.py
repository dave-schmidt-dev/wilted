"""Evaluate an inert template against an independent fixed expectation.

The CLI reads only the adjacent inert template. It compares that file with the
separate fixed synthetic inventory below to catch drift.
The evaluator never performs or authorizes live actions.
"""

from __future__ import annotations

import json
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any


_COST_CATEGORIES = [
    "storage",
    "api-egress",
    "builds",
    "compute",
    "speech",
    "labeling",
    "retries",
    "overruns",
    "aftermath",
]

# This deliberately synthetic value is the only inventory the evaluator accepts.
# It is not loaded from the project, environment, a service, or an account.
SIMULATED_INVENTORY: dict[str, Any] = {
    "mode": "offline-simulation-only",
    "enabled": False,
    "project": {
        "scope": "one-private-us-project",
        "region": "us-central1",
        "owner_count": 1,
    },
    "worker": {
        "count": 1,
        "platform": "linux/amd64",
        "runtime": "Cloud Run Jobs",
        "tasks": 1,
        "task_concurrency": 1,
        "build_base_image": "python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016",
        "built_image_digest": "missing",
    },
    "service": {"platform": "Cloud Run", "role": "API", "visibility": "private"},
    "scheduler": {
        "schedule": "hourly-poll",
        "enabled": False,
        "authentication": "required",
        "identity_scope": "single-purpose",
    },
    "limits": {"job_lifetime_minutes": 20, "max_attempts": 2},
    "storage": {
        "provider": "Cloud Storage",
        "visibility": "private",
        "uniform_access": True,
        "public_access_prevention": True,
        "generation_checks": True,
    },
    "media_transfer": {
        "path": "authenticated-api-only",
        "public_object_urls": False,
    },
    "shutdown": {
        "stop_admission": True,
        "disable_scheduler": True,
        "drain_and_fence_work": True,
        "stop_worker": True,
        "disable_service_ingress": True,
        "keep_private_return_channel_until_mac_ack": True,
        "verify_media_cache_and_receipts_before_disable_ingress": True,
        "preserve_both_stores_until_reconciled": True,
        "reconcile_into_mac": True,
        "retain_and_verify_media_and_receipts": True,
        "owner_only_cleanup": True,
        "stop_admission_on_budget_fault": True,
        "stop_admission_on_recovery_fault": True,
    },
    "cost_ceiling": {
        "aggregate_gross_usd": 10,
        "included_categories": _COST_CATEGORIES,
        "independent_proof": "missing",
        "per_service_limits_prove_ceiling": False,
        "alerts_or_credits_prove_ceiling": False,
    },
    "old_binary_copied_store_downgrade_proof": "missing",
    "separate_owner_permission": "missing",
}

_LIVE_BLOCKERS = (
    "independent proof of the aggregate gross cost ceiling is missing",
    "built worker image digest is missing",
    "old-binary copied-store downgrade proof is missing",
    "separate owner permission is missing",
    "this offline evaluator can never authorize live actions",
)
_TEMPLATE_PATH = Path(__file__).with_name("pilot-template.json")


class InventoryDenied(ValueError):
    """An input differs from the one fixed synthetic inventory."""


class TemplateDenied(ValueError):
    """The fixed adjacent template cannot be read or parsed safely."""


@dataclass(frozen=True)
class Evaluation:
    """Read-only result for the fixed offline inventory."""

    simulation_passed: bool
    live_blockers: tuple[str, ...]
    region: str
    worker_count: int
    platform: str
    runtime: str
    task_count: int
    task_concurrency: int
    lifetime_minutes: int
    retry_limit: int
    gross_ceiling_usd: int
    cost_proof_status: str


def _unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    """Build a JSON object while rejecting duplicate keys at every depth."""
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise TemplateDenied("duplicate key")
        result[key] = value
    return result


def _read_template() -> Any:
    """Read only the fixed adjacent template and reject duplicate JSON keys."""
    try:
        raw = _TEMPLATE_PATH.read_text(encoding="utf-8")
        return json.loads(raw, object_pairs_hook=_unique_object)
    except (OSError, UnicodeError, ValueError, RecursionError):
        raise TemplateDenied("fixed template is unreadable or invalid") from None


def _require_exact_value(observed: Any, expected: Any, path: str) -> None:
    """Reject missing, changed, wrongly typed, and unknown simulated fields."""
    if type(observed) is not type(expected):
        raise InventoryDenied(f"denied: invalid type at {path}")
    if type(expected) is dict:
        if observed.keys() != expected.keys():
            raise InventoryDenied(f"denied: input at {path} must match the fixed inventory")
        for key, expected_value in expected.items():
            _require_exact_value(observed[key], expected_value, f"{path}.{key}")
        return
    if type(expected) is list:
        if len(observed) != len(expected):
            raise InventoryDenied(f"denied: input at {path} must match the fixed inventory")
        for index, (value, expected_value) in enumerate(zip(observed, expected)):
            _require_exact_value(value, expected_value, f"{path}[{index}]")
        return
    if observed != expected:
        raise InventoryDenied(f"denied: input at {path} must match the fixed inventory")


def evaluate_inventory(inventory: Any) -> Evaluation:
    """Evaluate only the exact synthetic inventory and never authorize live work."""
    _require_exact_value(inventory, SIMULATED_INVENTORY, "inventory")
    return Evaluation(
        simulation_passed=True,
        live_blockers=_LIVE_BLOCKERS,
        region=inventory["project"]["region"],
        worker_count=inventory["worker"]["count"],
        platform=inventory["worker"]["platform"],
        runtime=inventory["worker"]["runtime"],
        task_count=inventory["worker"]["tasks"],
        task_concurrency=inventory["worker"]["task_concurrency"],
        lifetime_minutes=inventory["limits"]["job_lifetime_minutes"],
        retry_limit=inventory["limits"]["max_attempts"],
        gross_ceiling_usd=inventory["cost_ceiling"]["aggregate_gross_usd"],
        cost_proof_status=inventory["cost_ceiling"]["independent_proof"],
    )


def main(arguments: list[str] | None = None) -> int:
    """Print a dry-run for the built-in fixture and reject all CLI input."""
    argv = sys.argv[1:] if arguments is None else list(arguments)
    if argv:
        print("DENIED: the offline evaluator accepts no arguments or payloads.", file=sys.stderr)
        return 2

    try:
        result = evaluate_inventory(_read_template())
    except (InventoryDenied, TemplateDenied):
        print("BLOCKED: fixed pilot template is malformed, incomplete, or outside policy.", file=sys.stderr)
        return 1
    print("OFFLINE PILOT DRY RUN")
    print("SIMULATION: PASS (fixed synthetic inventory matches the control template)")
    print(
        "CONTROL SHAPE: api=Cloud Run API (private) "
        f"job={result.runtime} tasks={result.task_count} concurrency={result.task_concurrency} "
        "scheduler=hourly-disabled storage=private-uniform-public-access-prevented-generation-checked"
    )
    print(
        "INVENTORY: "
        f"region={result.region} workers={result.worker_count} platform={result.platform} "
        f"lifetime={result.lifetime_minutes}m max-attempts={result.retry_limit} "
        f"aggregate-gross-ceiling=${result.gross_ceiling_usd} proof={result.cost_proof_status}"
    )
    print("LIVE PILOT: BLOCKED")
    for blocker in result.live_blockers:
        print(f"BLOCKER: {blocker}")
    print(
        "FUTURE ACCEPTANCE: a real iPhone cellular check runs only inside an already approved pilot. "
        "It does not authorize a new pilot or broader rollout."
    )
    print("No live action is available from this program.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
