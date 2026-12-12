"""Generation-zero immutable files for synthetic SQLite feed-work tests."""

from __future__ import annotations

import hashlib
import os
import tempfile
from pathlib import Path
from typing import BinaryIO

from Server.storage import ObjectVersion


class ObjectConflict(ValueError):
    """An object key already points to bytes other than the pinned winner."""


class LocalSyntheticObjectStore:
    """Local model of Cloud Storage create-if-absent, restricted to a test root."""

    def __init__(self, root: Path) -> None:
        root = root.absolute()
        if root.is_symlink():
            raise ValueError("object root must not be a symlink")
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        stat = root.stat()
        if not root.is_dir() or stat.st_uid != os.geteuid() or stat.st_mode & 0o077:
            raise ValueError("object root must be private and owner controlled")
        self._root = root

    @staticmethod
    def _key_filename(key: str) -> str:
        if not isinstance(key, str) or not key or len(key) > 1024 or "\x00" in key:
            raise ValueError("invalid object key")
        return hashlib.sha256(key.encode("utf-8")).hexdigest() + ".object"

    def path_for(self, key: str) -> Path:
        return self._root / self._key_filename(key)

    def create_stage(self) -> Path:
        """Create a private, store-local temporary pathname for a streaming sink."""
        descriptor, name = tempfile.mkstemp(prefix=".asset-stage-", dir=self._root)
        os.close(descriptor)
        return Path(name)

    def put_generation_zero(self, key: str, source: Path | BinaryIO) -> ObjectVersion:
        """Persist one winner with atomic no-overwrite publication."""
        final_path = self.path_for(key)
        fd, stage_name = tempfile.mkstemp(prefix=".stage-", dir=self._root)
        stage_path = Path(stage_name)
        created = False
        try:
            digest = hashlib.sha256()
            total = 0
            with os.fdopen(fd, "wb") as staged:
                created = True
                if isinstance(source, Path):
                    reader = source.open("rb")
                    close_reader = True
                else:
                    reader = source
                    close_reader = False
                try:
                    while True:
                        chunk = reader.read(64 * 1024)
                        if not chunk:
                            break
                        staged.write(chunk)
                        digest.update(chunk)
                        total += len(chunk)
                    staged.flush()
                    os.fsync(staged.fileno())
                finally:
                    if close_reader:
                        reader.close()
            try:
                os.link(stage_path, final_path)
            except FileExistsError:
                return self._verified_existing(key, final_path)
            self._sync_directory()
            return ObjectVersion(key, 0, digest.hexdigest(), total)
        finally:
            if created and stage_path.exists():
                stage_path.unlink()

    def recover_generation_zero(self, key: str) -> ObjectVersion | None:
        """Recover the deterministic winner after a lost response or process exit."""
        path = self.path_for(key)
        if not path.exists():
            return None
        return self._verified_existing(key, path)

    def open(self, version: ObjectVersion) -> BinaryIO:
        if version.generation != 0:
            raise ValueError("synthetic objects expose generation zero only")
        recovered = self._verified_existing(version.key, self.path_for(version.key))
        if recovered != version:
            raise ObjectConflict("object version changed")
        return self.path_for(version.key).open("rb")

    def verify(self, version: ObjectVersion) -> bool:
        try:
            return self._verified_existing(version.key, self.path_for(version.key)) == version
        except (OSError, ObjectConflict, ValueError):
            return False

    def delete_generation_zero(self, version: ObjectVersion) -> bool:
        """Delete only the exact verified generation from the synthetic store."""
        if version.generation != 0:
            return False
        path = self.path_for(version.key)
        try:
            if self._verified_existing(version.key, path) != version:
                return False
            path.unlink()
            self._sync_directory()
            return True
        except (OSError, ObjectConflict, ValueError):
            return False

    def _verified_existing(self, key: str, path: Path) -> ObjectVersion:
        if path.is_symlink() or not path.is_file():
            raise ObjectConflict("immutable object is unavailable")
        digest = hashlib.sha256()
        total = 0
        with path.open("rb") as reader:
            while chunk := reader.read(64 * 1024):
                digest.update(chunk)
                total += len(chunk)
        return ObjectVersion(key, 0, digest.hexdigest(), total)

    def _sync_directory(self) -> None:
        directory_fd = os.open(self._root, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
