"""Descriptor-bound, bounded reads from immutable local test objects."""

from __future__ import annotations

import hashlib
import os
import stat
import threading
from collections import OrderedDict
from dataclasses import dataclass
from pathlib import Path

from Server.ranges import ByteRange


MAX_OBJECT_BYTES = 250 * 1024 * 1024
_READ_BLOCK = 64 * 1024


class MediaRejected(ValueError):
    """The requested immutable object or byte range is not safe to read."""


@dataclass(frozen=True, slots=True)
class MediaChunk:
    data: bytes
    total_bytes: int
    sha256: str
    content_type: str
    etag: str


class LocalObjectRangeReader:
    """Read only a bounded range while checking the same regular-file descriptor."""

    def __init__(self, root: Path) -> None:
        if root.is_symlink() or not root.is_dir():
            raise MediaRejected("invalid_object_root")
        root_stat = root.stat()
        if root_stat.st_uid != os.geteuid() or root_stat.st_mode & 0o077:
            raise MediaRejected("invalid_object_root")
        self._root = root.resolve(strict=True)
        self.bytes_read = 0
        self.hash_bytes_read = 0
        self._verified: OrderedDict[tuple[object, ...], bool] = OrderedDict()
        self._cache_lock = threading.Lock()
        self._metrics_lock = threading.Lock()

    def read(self, *, object_key: str, generation: int, expected_length: int,
             expected_sha256: str, media_type: str, byte_range: ByteRange) -> MediaChunk:
        if (type(generation) is not int or generation != 0 or type(expected_length) is not int
                or not 0 < expected_length <= MAX_OBJECT_BYTES or byte_range.end >= expected_length
                or len(expected_sha256) != 64 or any(ch not in "0123456789abcdef" for ch in expected_sha256)
                or media_type != "audio/mpeg"):
            raise MediaRejected("invalid_object")
        path = self._path_for(object_key)
        descriptor = -1
        try:
            before_path = path.lstat()
            if not stat.S_ISREG(before_path.st_mode) or before_path.st_nlink != 1:
                raise MediaRejected("object_changed")
            flags = (os.O_RDONLY | getattr(os, "O_CLOEXEC", 0) | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0))
            descriptor = os.open(path, flags)
            before_fd = os.fstat(descriptor)
            self._validate_file(before_path, before_fd, expected_length)
            fingerprint = self._fingerprint(path, before_fd, expected_length, expected_sha256)
            with self._cache_lock:
                verified = fingerprint in self._verified
                if verified:
                    self._verified.move_to_end(fingerprint)
            if not verified:
                self._verify_digest(descriptor, path, before_fd, expected_length, expected_sha256)
                self._remember_verified(fingerprint)
            chunks: list[bytes] = []
            offset = byte_range.start
            remaining = byte_range.length
            while remaining:
                amount = min(remaining, _READ_BLOCK)
                chunk = os.pread(descriptor, amount, offset)
                if len(chunk) != amount:
                    raise MediaRejected("object_changed")
                chunks.append(chunk)
                offset += amount
                remaining -= amount
            data = b"".join(chunks)
            after_fd = os.fstat(descriptor)
            after_path = path.lstat()
            self._validate_file(after_path, after_fd, expected_length)
            if (not self._same_identity(before_fd, after_fd)
                    or not self._same_identity(before_fd, after_path)
                    or self._fingerprint(path, after_fd, expected_length, expected_sha256) != fingerprint):
                raise MediaRejected("object_changed")
        except (OSError, ValueError) as error:
            if isinstance(error, MediaRejected):
                raise
            raise MediaRejected("object_unavailable") from error
        finally:
            if descriptor >= 0:
                os.close(descriptor)
        with self._metrics_lock:
            self.bytes_read += len(data)
        return MediaChunk(data, expected_length, expected_sha256, media_type,
                          '"sha256-' + expected_sha256 + '-' + str(generation) + '"')

    def _path_for(self, object_key: str) -> Path:
        if not isinstance(object_key, str) or not object_key or len(object_key.encode("utf-8")) > 1024:
            raise MediaRejected("invalid_object")
        filename = hashlib.sha256(object_key.encode("utf-8")).hexdigest() + ".object"
        return self._root / filename

    @staticmethod
    def _validate_file(path_stat: os.stat_result, fd_stat: os.stat_result, expected_length: int) -> None:
        if (not stat.S_ISREG(fd_stat.st_mode) or stat.S_ISLNK(path_stat.st_mode)
                or fd_stat.st_nlink != 1 or fd_stat.st_uid != os.geteuid()
                or fd_stat.st_mode & 0o077 or fd_stat.st_size != expected_length):
            raise MediaRejected("object_changed")

    def _verify_digest(self, descriptor: int, path: Path, before_fd: os.stat_result,
                       expected_length: int, expected_sha256: str) -> None:
        digest = hashlib.sha256()
        offset = 0
        while offset < expected_length:
            amount = min(_READ_BLOCK, expected_length - offset)
            chunk = os.pread(descriptor, amount, offset)
            if len(chunk) != amount:
                raise MediaRejected("object_changed")
            digest.update(chunk)
            offset += amount
            with self._metrics_lock:
                self.hash_bytes_read += amount
        after_fd = os.fstat(descriptor)
        after_path = path.lstat()
        self._validate_file(after_path, after_fd, expected_length)
        if (digest.hexdigest() != expected_sha256 or not self._same_identity(before_fd, after_fd)
                or not self._same_identity(before_fd, after_path)):
            raise MediaRejected("object_changed")

    @staticmethod
    def _fingerprint(path: Path, value: os.stat_result, expected_length: int,
                     expected_sha256: str) -> tuple[object, ...]:
        return (str(path), value.st_dev, value.st_ino, value.st_mode, value.st_nlink,
                value.st_uid, value.st_size, value.st_mtime_ns, value.st_ctime_ns,
                expected_length, expected_sha256)

    def _remember_verified(self, fingerprint: tuple[object, ...]) -> None:
        with self._cache_lock:
            self._verified[fingerprint] = True
            self._verified.move_to_end(fingerprint)
            while len(self._verified) > 256:
                self._verified.popitem(last=False)

    @staticmethod
    def _same_identity(left: os.stat_result, right: os.stat_result) -> bool:
        return (left.st_dev, left.st_ino, left.st_mode, left.st_nlink, left.st_uid,
                left.st_size, left.st_mtime_ns, left.st_ctime_ns) == (
                right.st_dev, right.st_ino, right.st_mode, right.st_nlink, right.st_uid,
                right.st_size, right.st_mtime_ns, right.st_ctime_ns)
