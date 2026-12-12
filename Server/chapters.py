"""Bounded embedded ID3 chapters and prepared-time mapping."""

from __future__ import annotations

import math
import unicodedata
from dataclasses import dataclass
from pathlib import Path


MAX_ID3_TAG_BYTES = 4 * 1024 * 1024
MAX_ID3_FRAMES = 10_000
MAX_CHAPTERS = 400
MAX_CHAPTER_ID_BYTES = 256
MAX_TITLE_CHARACTERS = 120


@dataclass(frozen=True, slots=True)
class ChapterMark:
    """A chapter title and point on the original audio clock."""

    title: str
    start_seconds: float


def read_embedded_id3_chapters(path: Path) -> list[ChapterMark] | None:
    """Read bounded ID3v2.3/v2.4 CHAP frames from the start of an MP3.

    Invalid optional chapter metadata is declined as a whole. The audio body
    is never loaded; at most one bounded ID3 tag is read.
    """
    if path.is_symlink() or not path.is_file():
        return None
    try:
        with path.open("rb") as source:
            header = source.read(10)
            if (len(header) != 10 or header[:3] != b"ID3"
                    or header[3] not in {3, 4}):
                return None
            version, flags = header[3], header[5]
            if (flags & 0x80 or (version == 4 and flags & 0x0C)
                    or (version == 3 and flags & 0x40)):
                return None
            tag_size = _synchsafe32(header, 6)
            if tag_size is None or tag_size <= 0 or tag_size > MAX_ID3_TAG_BYTES:
                return None
            tag = source.read(tag_size)
    except OSError:
        return None
    if len(tag) != tag_size:
        return None

    if version == 4 and flags & 0x10:
        if len(tag) < 10:
            return None
        tag = tag[:-10]

    cursor = 0
    if flags & 0x40:
        if len(tag) < 4:
            return None
        if version == 3:
            size = _big_endian32(tag, 0)
            if size is None or size > len(tag) - 4:
                return None
            cursor = 4 + size
        else:
            size = _synchsafe32(tag, 0)
            if size is None or size < 4 or size > len(tag):
                return None
            cursor = size

    chapters: list[ChapterMark] = []
    frame_count = 0
    while cursor + 10 <= len(tag) and frame_count < MAX_ID3_FRAMES:
        identifier = tag[cursor:cursor + 4]
        if identifier == b"\0\0\0\0":
            break
        if any(not (0x30 <= byte <= 0x39 or 0x41 <= byte <= 0x5A) for byte in identifier):
            return None
        frame_size = (_big_endian32(tag, cursor + 4) if version == 3
                      else _synchsafe32(tag, cursor + 4))
        if frame_size is None or frame_size <= 0 or frame_size > len(tag) - cursor - 10:
            return None
        body_start = cursor + 10
        body_end = body_start + frame_size
        if identifier == b"CHAP":
            mark = _parse_chapter(tag[body_start:body_end], version, tag[cursor + 9], len(chapters) + 1)
            if mark is None:
                return None
            chapters.append(mark)
            if len(chapters) > MAX_CHAPTERS:
                return None
        cursor = body_end
        frame_count += 1

    if not chapters or any(right.start_seconds < left.start_seconds
                           for left, right in zip(chapters, chapters[1:])):
        return None
    return chapters


def remap_chapters(chapters: list[ChapterMark], keeps: list[dict[str, float]]) -> list[dict[str, object]]:
    """Map chapter points to kept audio, snapping cut gaps forward.

    ``keeps`` uses the serialized source and output bounds from the manifest,
    matching the keep map consumed by the Mac worker response path.
    """
    if not keeps:
        return []
    result: list[dict[str, object]] = []
    previous_mapped = -math.inf
    last_end = keeps[-1].get("endSeconds")
    if type(last_end) not in (int, float) or not math.isfinite(last_end):
        raise ValueError("invalid_chapter_keep_map")
    for chapter in chapters:
        point = chapter.start_seconds
        if not math.isfinite(point) or point < 0:
            continue
        mapped: float | None = None
        for keep in keeps:
            start = keep.get("startSeconds")
            end = keep.get("endSeconds")
            output = keep.get("outputStartSeconds")
            if any(type(value) not in (int, float) or not math.isfinite(value)
                   for value in (start, end, output)) or start < 0 or start >= end or output < 0:
                raise ValueError("invalid_chapter_keep_map")
            if start <= point < end:
                mapped = output + point - start
                break
        if mapped is None and point < last_end:
            next_keep = next((keep for keep in keeps if keep["startSeconds"] >= point), None)
            if next_keep is not None:
                mapped = next_keep["outputStartSeconds"]
        if mapped is not None:
            mapped = max(mapped, previous_mapped)
            result.append({"startSeconds": mapped, "title": chapter.title})
            previous_mapped = mapped
    return result


def _parse_chapter(body: bytes, version: int, format_flags: int, ordinal: int) -> ChapterMark | None:
    terminator = body.find(b"\0", 0, MAX_CHAPTER_ID_BYTES + 1)
    if terminator <= 0 or terminator > MAX_CHAPTER_ID_BYTES:
        return None
    fields = terminator + 1
    if len(body) - fields < 16:
        return None
    milliseconds = _big_endian32(body, fields)
    if milliseconds is None or milliseconds == 0xFFFFFFFF:
        return None
    unsupported_mask = 0xC0 if version == 3 else 0x0C
    if format_flags & unsupported_mask:
        return None
    if (version == 3 and format_flags & 0x20) or (version == 4 and format_flags & 0x43):
        return None
    title = _subframe_title(body, version, fields + 16) or f"Chapter {ordinal}"
    clean = title.strip()[:MAX_TITLE_CHARACTERS] or f"Chapter {ordinal}"
    return ChapterMark(clean, milliseconds / 1000.0)


def _subframe_title(body: bytes, version: int, cursor: int) -> str | None:
    frames_read = 0
    while cursor + 10 <= len(body) and frames_read < 256:
        identifier = body[cursor:cursor + 4]
        if identifier == b"\0\0\0\0":
            return None
        size = (_big_endian32(body, cursor + 4) if version == 3
                else _synchsafe32(body, cursor + 4))
        if size is None or size <= 0 or size > len(body) - cursor - 10:
            return None
        start = cursor + 10
        end = start + size
        if identifier in {b"TIT2", b"TIT3"}:
            return _decode_title(body[start:end])
        cursor = end
        frames_read += 1
    return None


def _decode_title(payload: bytes) -> str | None:
    if not payload:
        return None
    encoding, content = payload[0], payload[1:]
    try:
        if encoding == 0:
            text = content.split(b"\0", 1)[0].decode("latin-1")
        elif encoding == 1:
            text = content.decode("utf-16")
        elif encoding == 2:
            text = content.decode("utf-16-be")
        elif encoding == 3:
            text = content.split(b"\0", 1)[0].decode("utf-8")
        else:
            return None
    except (UnicodeDecodeError, UnicodeError):
        return None
    clean = "".join(character for character in text if ord(character) >= 32 and ord(character) != 127)
    return unicodedata.normalize("NFC", clean)


def _big_endian32(data: bytes, offset: int) -> int | None:
    if offset < 0 or offset + 4 > len(data):
        return None
    return int.from_bytes(data[offset:offset + 4], "big")


def _synchsafe32(data: bytes, offset: int) -> int | None:
    if offset < 0 or offset + 4 > len(data):
        return None
    values = data[offset:offset + 4]
    if any(value & 0x80 for value in values):
        return None
    return (values[0] << 21) | (values[1] << 14) | (values[2] << 7) | values[3]
