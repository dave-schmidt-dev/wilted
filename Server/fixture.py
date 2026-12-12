"""No-network publisher and consumers for synthetic cloud fixture tests."""

from __future__ import annotations

import copy
import hashlib
import json
from dataclasses import dataclass
from pathlib import Path
from typing import Any


FIXTURE_PATH = Path(__file__).resolve().parents[1] / "contracts" / "fixtures" / "cloud-parity.json"


def load_fixture(path: Path = FIXTURE_PATH) -> dict[str, Any]:
    """Load the shared synthetic vector without contacting a remote service."""
    value = json.loads(path.read_text(encoding="utf-8"))
    if value.get("fixtureVersion") != 1 or value.get("operation") != "cloudParity":
        raise ValueError("unsupported cloud parity fixture")
    return value


@dataclass(frozen=True)
class VerifiedMedia:
    """A byte payload whose revision, size, and digest are checked on use."""

    item_id: str
    revision_id: str
    content_hash: str
    data: bytes

    def verify(self, data: bytes) -> bytes:
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        if len(data) != len(self.data) or digest != self.content_hash:
            raise ValueError("media bytes failed verification")
        return data


class SyntheticPublisher:
    """Serve one in-memory catalog and one immutable, verified fixture asset."""

    def __init__(self, fixture: dict[str, Any], item_id: str, revision_id: str) -> None:
        source = fixture["input"]
        expected = fixture["expected"]
        media_spec = source["mediaExamples"]["primary"]
        media_expected = expected["mediaExamples"]["primary"]
        payload = media_spec["utf8"].encode("utf-8")
        self._media = VerifiedMedia(item_id, revision_id, media_expected["contentHash"], payload)
        self._media.verify(payload)
        if len(payload) != media_expected["byteCount"]:
            raise ValueError("fixture media byte count disagrees")
        self._catalogs = source["catalog"]
        self._catalog_key = item_id, revision_id
        self._catalog: dict[str, Any] | None = None
        self._rendered: dict[tuple[str, str], VerifiedMedia] = {}
        self.render_count = 0

    def advance(self) -> None:
        """Advance to the fixture's changed catalog snapshot."""
        if self._catalog is None:
            self._catalog = copy.deepcopy(self._catalogs["initial"])
            self._render_once()
        advanced = self._catalogs["advanced"]
        if advanced["version"] <= self._catalog["version"]:
            raise ValueError("catalog versions must advance")
        self._catalog = copy.deepcopy(advanced)

    def _render_once(self) -> None:
        if self._catalog_key not in self._rendered:
            self._rendered[self._catalog_key] = self._media
            self.render_count += 1

    def poll(self) -> dict[str, Any]:
        """Return the same catalog on duplicate polls and cache the render once."""
        if self._catalog is None:
            self._catalog = copy.deepcopy(self._catalogs["initial"])
        self._render_once()
        snapshot = copy.deepcopy(self._catalog)
        snapshot["itemID"] = self._media.item_id
        snapshot["revisionID"] = self._media.revision_id
        return snapshot

    def read_media(self, revision_id: str) -> bytes:
        """Return the active synthetic payload only for its current revision."""
        if self._catalog is None:
            raise ValueError("catalog has not been published")
        if revision_id != self._media.revision_id:
            raise ValueError("stale media revision")
        self._render_once()
        return self._media.verify(self._rendered[self._catalog_key].data)

    def read_range(self, revision_id: str, start: int, end: int) -> bytes:
        """Read an inclusive byte range, rejecting stale or invalid requests."""
        data = self.read_media(revision_id)
        if isinstance(start, bool) or isinstance(end, bool) or start < 0 or end < start or end >= len(data):
            raise ValueError("invalid media range")
        return data[start : end + 1]


class SimulatedConsumer:
    """A phone or Mac consumer with an idempotent catalog cursor and cache."""

    def __init__(self, name: str) -> None:
        self.name = name
        self.catalog: dict[str, Any] | None = None
        self._seen_version = 0
        self.cached: dict[str, bytes] = {}

    def poll(self, publisher: SyntheticPublisher) -> None:
        snapshot = publisher.poll()
        version = snapshot["version"]
        if version < self._seen_version:
            return
        if version == self._seen_version and self.catalog is not None and snapshot != self.catalog:
            raise ValueError("catalog changed without a version advance")
        self.catalog = snapshot
        self._seen_version = version

    def accept_media(self, data: bytes, *, revision_id: str, content_hash: str, byte_count: int) -> bytes:
        """Verify catalog revision, byte count, and digest before caching bytes."""
        if self.catalog is None or self.catalog["revisionID"] != revision_id:
            raise ValueError("stale media revision")
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        if len(data) != byte_count or digest != content_hash:
            raise ValueError("media bytes failed verification")
        self.cached[revision_id] = bytes(data)
        return self.cached[revision_id]

    def download(self, publisher: SyntheticPublisher, *, content_hash: str, byte_count: int) -> bytes:
        """Fetch and verify the catalog's current revision from the fixture."""
        if self.catalog is None:
            raise ValueError("consumer has no catalog")
        revision_id = self.catalog["revisionID"]
        data = publisher.read_media(revision_id)
        return self.accept_media(data, revision_id=revision_id, content_hash=content_hash, byte_count=byte_count)
