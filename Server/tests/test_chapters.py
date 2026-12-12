"""Offline parity checks for bounded embedded ID3 chapter metadata."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from Server.chapters import ChapterMark, read_embedded_id3_chapters, remap_chapters


def _synchsafe(value: int) -> bytes:
    return bytes(((value >> 21) & 0x7F, (value >> 14) & 0x7F,
                  (value >> 7) & 0x7F, value & 0x7F))


def _frame(identifier: bytes, body: bytes, version: int) -> bytes:
    size = len(body).to_bytes(4, "big") if version == 3 else _synchsafe(len(body))
    return identifier + size + b"\0\0" + body


def _chapter(element_id: bytes, milliseconds: int, title: str | None, version: int) -> bytes:
    body = element_id + b"\0" + milliseconds.to_bytes(4, "big") + b"\xff" * 12
    if title is not None:
        title_body = b"\x03" + title.encode("utf-8")
        body += _frame(b"TIT2", title_body, version)
    return _frame(b"CHAP", body, version)


def _tag(frames: bytes, version: int = 4, flags: int = 0) -> bytes:
    return b"ID3" + bytes((version, 0, flags)) + _synchsafe(len(frames)) + frames + b"audio"


class ChapterReaderTests(unittest.TestCase):
    def _write(self, raw: bytes) -> Path:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        path = Path(temp.name) / "episode.mp3"
        path.write_bytes(raw)
        return path

    def test_reads_ordered_v23_and_v24_chapters_and_title_fallback(self) -> None:
        frames23 = _chapter(b"one", 1000, " Opening ", 3) + _chapter(b"two", 5000, None, 3)
        self.assertEqual(read_embedded_id3_chapters(self._write(_tag(frames23, 3))), [
            ChapterMark("Opening", 1.0), ChapterMark("Chapter 2", 5.0),
        ])
        frames24 = _chapter(b"one", 1000, "Intro", 4)
        self.assertEqual(read_embedded_id3_chapters(self._write(_tag(frames24))), [
            ChapterMark("Intro", 1.0),
        ])

    def test_normalizes_decomposed_unicode_before_title_limit(self) -> None:
        long_title = "e\u0301" * 127
        frames = _chapter(b"one", 1000, long_title, 4)
        marks = read_embedded_id3_chapters(self._write(_tag(frames)))
        self.assertEqual(marks, [ChapterMark("é" * 120, 1.0)])

    def test_rejects_invalid_tag_or_nonmonotonic_chapters_as_a_whole(self) -> None:
        decreasing = _chapter(b"one", 5000, "Later", 4) + _chapter(b"two", 1000, "Earlier", 4)
        self.assertIsNone(read_embedded_id3_chapters(self._write(_tag(decreasing))))
        invalid_frame = _frame(b"CHAP", b"bad", 4)
        self.assertIsNone(read_embedded_id3_chapters(self._write(_tag(invalid_frame))))
        self.assertIsNone(read_embedded_id3_chapters(self._write(b"ID3\x02\0\0\0\0\0\0")))

    def test_respects_v24_footer_and_tag_size_limit(self) -> None:
        chapter = _chapter(b"one", 2000, "Opening", 4)
        tag_body = chapter + b"\0" * 10
        footer = b"3DI" + bytes((4, 0, 0x10)) + _synchsafe(len(tag_body))
        raw = b"ID3" + bytes((4, 0, 0x10)) + _synchsafe(len(tag_body)) + tag_body + b"audio"
        # Swift removes the declared trailing footer from the tag bytes.
        self.assertEqual(read_embedded_id3_chapters(self._write(raw)), [ChapterMark("Opening", 2.0)])
        oversized = b"ID3\x04\0\0" + _synchsafe(4 * 1024 * 1024 + 1)
        self.assertIsNone(read_embedded_id3_chapters(self._write(oversized)))
        self.assertEqual(len(footer), 10)

    def test_maps_gaps_forward_and_omits_points_after_final_kept_sound(self) -> None:
        chapters = [ChapterMark(title, point) for title, point in (
            ("Start", 0.0), ("At cut", 10.0), ("Inside cut", 15.0),
            ("Next sound", 20.0), ("Last second", 49.0), ("End", 50.0), ("Tail", 60.0),
        )]
        keeps = [
            {"startSeconds": 0.0, "endSeconds": 10.0, "outputStartSeconds": 0.0},
            {"startSeconds": 20.0, "endSeconds": 30.0, "outputStartSeconds": 10.0},
            {"startSeconds": 40.0, "endSeconds": 50.0, "outputStartSeconds": 20.0},
        ]
        mapped = remap_chapters(chapters, keeps)
        self.assertEqual(mapped, [
            {"startSeconds": 0.0, "title": "Start"},
            {"startSeconds": 10.0, "title": "At cut"},
            {"startSeconds": 10.0, "title": "Inside cut"},
            {"startSeconds": 10.0, "title": "Next sound"},
            {"startSeconds": 29.0, "title": "Last second"},
        ])
        self.assertEqual(remap_chapters(chapters, []), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
