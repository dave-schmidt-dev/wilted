"""Closed media-format and byte-budget rules for the Linux speech worker."""

from __future__ import annotations

from pathlib import Path


MAX_AUDIO_BYTES = 250 * 1024 * 1024
MAX_AUDIO_SECONDS = 12 * 60 * 60
OUTPUT_MEDIA_TYPE = "audio/mpeg"
_FORMATS = {
    "audio/mpeg": "mp3", "audio/mp3": "mp3",
    "audio/wav": "wav", "audio/x-wav": "wav", "audio/vnd.wave": "wav",
}


class AudioRejected(ValueError):
    """Audio is not an explicitly supported bounded input."""


def source_demuxer(media_type: str, path: Path) -> str:
    """Resolve only a closed MIME set; never infer FFmpeg protocols or URLs."""
    if path.is_symlink() or not path.is_file() or path.stat().st_size <= 0:
        raise AudioRejected("invalid_source_audio")
    if path.stat().st_size > MAX_AUDIO_BYTES:
        raise AudioRejected("source_audio_too_large")
    demuxer = _FORMATS.get(media_type.split(";", 1)[0].strip().lower())
    if demuxer is None:
        raise AudioRejected("unsupported_audio_type")
    return demuxer
