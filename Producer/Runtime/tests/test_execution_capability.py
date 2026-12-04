"""Tests for execution capability gating (Task 4.2)."""

from __future__ import annotations

import pytest

from wilted.execution_capability import (
    ExecutionCapabilityError,
    execution_capability_scope,
)
from wilted.llm import create_backend


class TestGatedFactories:
    def test_create_backend_fails_without_capability(self) -> None:
        with pytest.raises(ExecutionCapabilityError, match="PipelineRunner execution capability"):
            create_backend("mlx", model="test-model")

    def test_gated_factories_succeed_inside_scope(self, tmp_path) -> None:
        with execution_capability_scope(owner_id="scope-test", data_dir=tmp_path):
            backend = create_backend("mlx", model="test-model")
        assert backend.model_name == "test-model"
