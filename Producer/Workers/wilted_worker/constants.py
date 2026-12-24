"""Worker module split from wilted_pipeline.py."""
from __future__ import annotations
import contextlib
import difflib
import errno
import fcntl
import html
import json
import logging
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path

PROTOCOL_VERSION = 2

CUT_TOOLS = ("ffmpeg", "ffprobe")

PUBLISHED_TRANSCRIPT_GAP_FLOOR_S = 45.0

PUBLISHED_TRANSCRIPT_GAP_FRACTION = 0.005

# Logical identity shared with the Swift app, the aligned-transcript cache and
# replay records. Producer/Runtime/src/wilted/transcribe.py resolves it to the
# verified packaged BF16 weights only at the live speech-daemon boundary.
ALIGNED_STT_MODEL = "mlx-community/parakeet-tdt-0.6b-v3"

# The 8-bit choice's logical identity. It names the same pinned BF16 snapshot
# to the runtime, which asks the speech daemon to load it with the int8 kernel;
# the aligned cache and every refill decode keep it separate from the 16-bit ID.
ALIGNED_STT_INT8_MODEL = "wilted/parakeet-tdt-0.6b-v3-int8"

# Pinned 4-bit Cohere Transcribe 2.0 Q4 identity and upstream revision served by
# speech-stack (nativ-community/cohere-transcribe-2.0-4bit, Apache-2.0).
ALIGNED_STT_COHERE_MODEL = "cohere-transcribe-2.0-q4"
ALIGNED_STT_COHERE_REVISION = "46ce3bb1af85663f7e4fdb051325b734f49a3a26"

# The cloud transcription model: Parakeet 0.6B v3 int8 run as a Cloud Run job. It is a model
# identity, not a route, so every route reads its saved transcript and none runs local speech.
ALIGNED_STT_CLOUD_MODEL = "cloud-parakeet-0.6b-v3-int8"

# The transcription models a current app may request for audio-aligned work.
ALIGNED_STT_MODELS = (
    ALIGNED_STT_MODEL,
    ALIGNED_STT_INT8_MODEL,
    ALIGNED_STT_COHERE_MODEL,
    ALIGNED_STT_CLOUD_MODEL,
)

# The model files the cloud job must report, as pinned in Server/model.lock and
# Server/runtime.py. A result naming other hashes did not come from the admitted model.
CLOUD_MODEL_HASHES = {
    "decoder.int8.onnx": "0222a86147299d4dee90edf95b6d13827edb42ad8b7c9cf0b2582f030937c0b5",
    "encoder.int8.onnx": "1afbe69c1ffdabee94755f42e4daf1d93549131a3da11356bda84fcef0f2c479",
    "joiner.int8.onnx": "cbd02f3696e9944970111fb439d9c3fd365a80374565f13f2b9c7007d253fc98",
    "tokens.txt": "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d",
}

# Measured on the spike's real execution: 2 vCPU x $0.000018 + 4 GiB x $0.000002 per second.
CLOUD_USD_PER_EXECUTION_SECOND = 0.000044

# The job refuses more audio than this (Server/transcribe_job.py MAX_AUDIO_SECONDS).
CLOUD_MAX_AUDIO_SECONDS = 4 * 60 * 60

# Task timeout = max(floor, duration / 3 + 300 s), capped.
CLOUD_TASK_TIMEOUT_FLOOR_S = 600
CLOUD_TASK_TIMEOUT_CAP_S = 3 * 60 * 60

# The prepare job's run limit adds every stage to the transcription limit:
# max(600 s, audio / 3 + 300 s) for transcription (the smallest model run is
# about ten minutes), 600 s for downloading, 600 s for AI retries, and
# audio / 10 + 300 s for rendering. That limit is also the reserved compute time.
CLOUD_PREPARE_TRANSCRIPTION_FLOOR_S = 600
CLOUD_PREPARE_TRANSCRIPTION_AUDIO_DIVISOR = 3
CLOUD_PREPARE_TRANSCRIPTION_BASE_S = 300
CLOUD_PREPARE_DOWNLOAD_TIMEOUT_S = 600
CLOUD_PREPARE_AI_RETRY_TIMEOUT_S = 600
CLOUD_PREPARE_RENDER_AUDIO_DIVISOR = 10
CLOUD_PREPARE_RENDER_BASE_S = 300

# Gemini pricing for the prepare job, per million tokens (published list price):
# its reservation counts 16 input tokens per audio second (8 to 11.3 measured,
# 12 estimated for dense talk) and at most 8,192 output tokens per request including thinking.
CLOUD_PREPARE_MODEL_USD_PER_MILLION_INPUT = 1.50
CLOUD_PREPARE_MODEL_USD_PER_MILLION_OUTPUT = 7.50
CLOUD_PREPARE_TOKENS_PER_AUDIO_SECOND = 16
CLOUD_PREPARE_MAX_OUTPUT_TOKENS = 8192

# Download egress is billed at $0.12 per GiB, and the job refuses source audio
# larger than 250 MiB before downloading it.
CLOUD_TRANSFER_USD_PER_GIB = 0.12
CLOUD_PREPARE_MAX_SOURCE_BYTES = 262_144_000

# A saved cloud transcript is kept this long, and the store never exceeds this many bytes.
CLOUD_STORE_RETENTION_S = 30 * 24 * 60 * 60
CLOUD_STORE_MAX_BYTES = 256 * 1024 * 1024

# The model an app built before engine v13 still names in its removal requests.
# The app runs this checkout's worker, so it meets the new model before it is
# rebuilt; its requests are served with ALIGNED_STT_MODEL rather than refused.
ALIGNED_STT_PREVIOUS_MODEL = "mlx-community/parakeet-tdt-1.1b"

# Version 6 transcripts reconcile microgaps with complete-cue alignment evidence.
ALIGNED_STT_CACHE_SCHEMA_VERSION = 6

# Parakeet computes a token's end as its start plus its duration, and the next
# token's start from its own frame step, so two adjacent tokens can disagree by
# a few ulps. A word fragment is still contiguous with the token before it when
# it starts this much earlier; a real overlapping chunk stitch is far larger.
SPLIT_WORD_CONTIGUITY_TOLERANCE_S = 0.001

ALIGNED_STT_CACHE_MAXIMUM_ENTRIES = 32

ALIGNED_TIMING_TAIL_ALLOWANCE_S = 3.0

# Swift's transcript storage limits (WiltedKit `TranscriptCue` and `Transcript`). A cue Swift cannot
# store is dropped there while its text stays in the plain transcript, so a Cohere job must never
# send one. `WiltedKit/Tests` / `PodcastPreparationPipelineTests+CohereStorageLimits` compare these
# lines with the Swift values; keep one `NAME = integer` per line.
SWIFT_CUE_TEXT_MAX_UTF8_BYTES = 8192
SWIFT_TRANSCRIPT_TEXT_MAX_UTF8_BYTES = 500000
SWIFT_TRANSCRIPT_MAX_CUE_COUNT = 20000
SWIFT_TRANSCRIPT_CUES_MAX_ENCODED_BYTES = 1000000

RENDER_DURATION_TOLERANCE_S = 0.35

RENDER_PROGRESS_INTERVAL_S = 1.0

RENDER_TIMEOUT_S = 7_200.0

# Silence trimming. Audio at or below this level counts as silence. Speech and
# produced room tone sit far above it, so a noisy recording finds no silence
# and is left alone, which is the safe direction. On a 98-minute episode
# (measured 2026-10-20, ffmpeg 9.0) -50 dB found 600 pauses of 0.5 s or more
# and trimmed 202 s; -35 dB and -60 dB found 782 and 492, so the count changes
# smoothly with the floor and this choice is not on an edge.
SILENCE_NOISE_FLOOR_DB = -50

# Every pause longer than this is shortened to it, half on each side.
SILENCE_KEPT_PAUSE_S = 0.5

# The shortest silence the detector reports: half the kept pause, so the two
# halves of a pause that an ad cut joins together are both seen.
SILENCE_DETECT_MIN_S = 0.25

# Silence this close to the start or end of the prepared audio, or to the next
# silence, is treated as touching it.
SILENCE_EDGE_TOLERANCE_S = 0.05

# A kept piece shorter than this is dropped rather than kept as a sliver, by
# pause trimming and by the ad cut map alike.
SILENCE_MIN_KEEP_S = 0.01

# The Mac stores at most 512 kept intervals per preparation; trimming stops
# below that, taking the longest pauses first.
SILENCE_MAX_KEEP_INTERVALS = 500

# The detection pass decodes the whole episode once: 8.4 s for the same
# 98-minute MP3 (2026-10-20). The bound only stops a wedged decoder.
SILENCE_DETECT_TIMEOUT_S = 900.0

FFPROBE_TIMEOUT_S = 60

STT_EVICTION_BARRIER_TIMEOUT_S = 10.0

MAXIMUM_TOTAL_AD_SHARE = 0.6

NOMINATED_SECONDS_FLOOR = 15.0

NOMINATED_SHARE_FLOOR = 0.005

FORWARDED_WARNING_LIMIT = 20

TIMED_MEDIA_TYPES = {
    "text/vtt": "vtt",
    "application/x-subrip": "srt",
    "application/srt": "srt",
    "text/srt": "srt",
    "application/json": "podcast-json",
}
