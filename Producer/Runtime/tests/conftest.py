"""Shared test fixtures for wilted."""

from __future__ import annotations

import sys

import pytest

_TEST_MARKERS = {
    "test_edge_cases.py": ("integration",),
    "test_execution_capability.py": ("integration",),
    "test_llm.py": ("unit",),
    "test_llm_metal.py": ("integration",),
    "test_speech_wait.py": ("unit",),
    "test_speech_wait_deadlines.py": ("unit",),
    "test_transcribe.py": ("unit",),
}

_RUNTIME_PREFIXES = ("wilted", "speech_stack")
_REAL_RUNTIME_MODULES: dict[str, object] = {}


def _is_runtime_module(name: str) -> bool:
    return any(name == prefix or name.startswith(f"{prefix}.") for prefix in _RUNTIME_PREFIXES)


def pytest_collection_finish(session: pytest.Session) -> None:
    """Snapshot real runtime modules after collection, before worker tests stub sys.modules."""
    del session
    for name, module in list(sys.modules.items()):
        if _is_runtime_module(name) and getattr(module, "__file__", None):
            _REAL_RUNTIME_MODULES[name] = module


@pytest.fixture(autouse=True)
def _restore_real_runtime_modules():
    """Restore real runtime modules if earlier worker tests left stub modules in sys.modules."""
    if _REAL_RUNTIME_MODULES:
        for name, module in list(sys.modules.items()):
            if _is_runtime_module(name) and getattr(module, "__file__", None) is None:
                sys.modules.pop(name, None)
        sys.modules.update(_REAL_RUNTIME_MODULES)


@pytest.fixture(autouse=True)
def isolated_data(tmp_path):
    """Give every test its own temporary data directory."""
    data_dir = tmp_path / "data"
    data_dir.mkdir(parents=True)
    yield data_dir


@pytest.fixture
def execution_capability(isolated_data):
    """Activate worker-equivalent ML authority for direct stage tests."""
    from wilted.execution_capability import execution_capability_scope

    with execution_capability_scope(owner_id="test", data_dir=isolated_data):
        yield


def pytest_collection_modifyitems(items: list[pytest.Item]) -> None:
    """Apply suite-tier markers centrally instead of scattering file edits."""
    for item in items:
        filename = item.path.name
        for marker in _TEST_MARKERS.get(filename, ()):
            item.add_marker(getattr(pytest.mark, marker))
