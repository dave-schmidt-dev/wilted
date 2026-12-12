"""Typed immutable-object boundary used by local parity and Linux rendering."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Callable, Protocol


@dataclass(frozen=True, slots=True)
class ObjectVersion:
    """Verified immutable generation of one original or prepared asset."""

    key: str
    generation: int
    content_sha256: str
    byte_count: int


class ImmutableObjectStore(Protocol):
    """Generation-zero storage used before any paid rendering begins."""

    def put_generation_zero(self, key: str, source: Path | BinaryIO) -> ObjectVersion: ...

    def open(self, version: ObjectVersion) -> BinaryIO: ...

    def verify(self, version: ObjectVersion) -> bool: ...


class ProgressReporter(Protocol):
    """Small progress callback; messages must be fixed safe status labels."""

    def __call__(self, *, completed: int, total: int, message: str) -> None: ...


@dataclass(frozen=True, slots=True)
class RenderedAsset:
    """A renderer's completed temporary media, ready for immutable pinning."""

    path: Path
    content_sha256: str
    byte_count: int
    pipeline_revision: str
    policy_version: str
    progress: ProgressReporter | None = None
    manifest: dict[str, object] | None = None
    manifest_sha256: str | None = None
    duration_seconds: float | None = None
    test_fixture: bool = False
    temporary_output: bool = False


class Renderer(Protocol):
    """Task 2.2's callable Linux renderer; never called inside SQLite."""

    def render(self, *, original: Path, source_media_type: str,
               source_version: ObjectVersion, source_etag: str | None,
               episode_id: str, policy: dict, lease_token: str,
               checkpoints, progress: ProgressReporter) -> RenderedAsset: ...
