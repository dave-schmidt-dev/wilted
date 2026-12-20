"""Tests for transcript ingestion — tier-3 local transcription (transcribe.py)."""

from __future__ import annotations

import json
from pathlib import Path
from unittest.mock import patch

import pytest
from speech_stack import client, isolated

from wilted.transcribe import (
    COHERE_TRANSCRIBE_2_0_Q4_MODEL,
    COHERE_TRANSCRIBE_2_0_Q4_REVISION,
    PARAKEET_TDT_0_6B_V3_INT8_MODEL,
    PARAKEET_TDT_0_6B_V3_MODEL,
    PARAKEET_TDT_0_6B_V3_WEIGHTS,
    CohereUntimedTranscript,
    TranscriptionAborted,
    TranscriptionEpisodeFault,
    TranscriptionError,
    TranscriptionServiceUnavailable,
    TranscriptionTimeout,
    TranscriptionWorkerError,
    _daemon_model,
    transcribe_audio,
)

pytestmark = pytest.mark.usefixtures("execution_capability")

@pytest.fixture(autouse=True)
def cached_weights(monkeypatch, tmp_path):
    monkeypatch.setenv("HOME", str(tmp_path))
    with patch(
        "huggingface_hub.hf_hub_download", side_effect=lambda repo, filename, **kwargs: "/fixture/bf16/" + filename
    ) as fetch:
        yield fetch


# ---------------------------------------------------------------------------
# Tier 3: Local transcription
# ---------------------------------------------------------------------------


class TestTranscribeAudio:
    """Tier-3 dispatches to the resident speech daemon; mock that seam.

    M2 daemon cutover: the ONLY boundary now is
    ``wilted.transcribe.client.stt_path(audio_path, **params)``, which returns
    ``{"text", "segments", ...}`` with segments already sentence-split,
    text-stripped, and keyed ``start_s``/``end_s``/``text``. There is no
    isolated-spawn fallback (``isolated.run`` is never called from this path).
    """

    @pytest.mark.parametrize(
        "sentences",
        [
            pytest.param([(0.0, 3.0, "Hello world."), (3.5, 7.0, "Testing transcription.")], id="two-sentences"),
            pytest.param([(0.0, 1.0, "Hello world"), (1.0, 2.5, "Second line")], id="contiguous-segments"),
        ],
    )
    @patch("wilted.transcribe.client.stt_path")
    def test_transcribes_audio(self, mock_stt_path, sentences):
        """Maps ``result["segments"]`` (start_s/end_s/text) to TranscriptSegment."""
        mock_stt_path.return_value = _canned_result(sentences)

        segments = transcribe_audio(Path("/tmp/test.mp3"))

        assert [(s.start_s, s.end_s, s.text) for s in segments] == sentences

        # Dispatched with the audio path positional and the rest as kwargs.
        (audio_path,), kwargs = mock_stt_path.call_args
        assert audio_path == "/tmp/test.mp3"
        assert kwargs["model"] == "/fixture/bf16"

    @patch("wilted.transcribe.client.stt_path")
    def test_accepts_str_audio_path(self, mock_stt_path):
        """Regression: the completion log does ``audio_path.name``, which
        AttributeError'd when a caller passed a ``str`` (the CLI and the podcast
        pipeline both do). The signature is ``str | Path`` and coerces on entry,
        so the success path — which reaches that log line — must not crash.
        """
        mock_stt_path.return_value = {
            "text": "String path works.",
            "segments": [{"start_s": 0.0, "end_s": 2.0, "text": "String path works."}],
        }

        segments = transcribe_audio("/tmp/episode.mp3")  # bare str, not Path

        assert len(segments) == 1
        assert segments[0].text == "String path works."
        # The request payload still carries the stringified path unchanged.
        (audio_path,), _kwargs = mock_stt_path.call_args
        assert audio_path == "/tmp/episode.mp3"

class TestDaemonModelResolution:
    """The daemon loads verified packaged BF16 weights under the logical ID.

    Wilted, the installed app, the aligned-transcript cache and replay records
    keep naming ``mlx-community/parakeet-tdt-0.6b-v3``. Only the live daemon
    call resolves that identity to the physical BF16 repository.
    """

    _RESULT = {
        "text": "Hello.",
        "segments": [{"start_s": 0.0, "end_s": 1.0, "text": "Hello."}],
    }

    @pytest.mark.parametrize(
        ("name", "expected"),
        [
            pytest.param(PARAKEET_TDT_0_6B_V3_MODEL, "/fixture/bf16", id="sixteen-bit-logical-name"),
            pytest.param(PARAKEET_TDT_0_6B_V3_WEIGHTS, "/fixture/bf16", id="sixteen-bit-weights-name"),
            pytest.param(PARAKEET_TDT_0_6B_V3_INT8_MODEL, "/fixture/bf16#linear-int8-g64", id="eight-bit-suffix"),
        ],
    )
    def test_bf16_snapshot_is_pinned_for_every_model_name(self, cached_weights, name, expected):
        # Only the eight-bit name carries the daemon suffix; the sixteen-bit names never do.
        assert _daemon_model(name) == expected
        assert [c.args for c in cached_weights.call_args_list] == [
            ("rahulsharmavishwakarma/vesper-parakeet-tdt-0.6b-v3-mlx-bf16", file)
            for file in ("config.json", "model.safetensors")
        ]
        for call in cached_weights.call_args_list:
            assert call.kwargs == {
                "revision": "5668bb2ddf29647ad38cecda5f09371a306381e5", "token": False, "local_files_only": True,
            }

    def test_settings_download_is_used_for_both_precisions(self, tmp_path, cached_weights):
        folder = (tmp_path / "Library/Application Support/Wilted/Models/parakeet-tdt-0.6b-v3-bf16"
                  / "5668bb2ddf29647ad38cecda5f09371a306381e5")
        folder.mkdir(parents=True)
        for filename, size in (("config.json", 244_093), ("model.safetensors", 1_254_184_375)):
            with (folder / filename).open("wb") as file:
                file.truncate(size)
        assert _daemon_model(PARAKEET_TDT_0_6B_V3_MODEL) == "/fixture/bf16"
        cached_weights.reset_mock()
        (folder / "wilted-manifest.json").write_text(json.dumps({
            "schemaVersion": 1, "bundleIdentifier": "com.zerodelta.wilted.mac",
            "assetID": "parakeet-transcription", "revision": folder.name, "installedAt": 1,
            "files": [{"name": "config.json", "byteCount": 244_093,
                       "sha256": "f320f1292511f34ec47f513755fe20fd01dbfc09a925d42730e66059a6e1ef4c"},
                      {"name": "model.safetensors", "byteCount": 1_254_184_375,
                       "sha256": "77f8ac63bc6df3cf31cff8c6a1ea045c8c964de5ccee257fd54152cd9eaa091b"}],
        }))
        assert _daemon_model(PARAKEET_TDT_0_6B_V3_MODEL) == str(folder)
        assert _daemon_model(PARAKEET_TDT_0_6B_V3_INT8_MODEL) == str(folder) + "#linear-int8-g64"
        cached_weights.assert_not_called()
        (folder / "config.json").unlink()
        assert _daemon_model(PARAKEET_TDT_0_6B_V3_MODEL) == "/fixture/bf16"

    def test_absent_snapshot_reports_settings_action(self, cached_weights):
        from huggingface_hub.errors import LocalEntryNotFoundError

        cached_weights.side_effect = LocalEntryNotFoundError("absent")
        with pytest.raises(TranscriptionError, match="Tools & Models"):
            _daemon_model(PARAKEET_TDT_0_6B_V3_MODEL)

    @patch("wilted.transcribe.client.stt_path")
    def test_eight_bit_request_reaches_the_daemon_with_the_suffix(self, mock_stt_path):
        mock_stt_path.return_value = self._RESULT

        transcribe_audio(Path("/tmp/test.mp3"), model_name=PARAKEET_TDT_0_6B_V3_INT8_MODEL)

        assert mock_stt_path.call_args.kwargs["model"] == "/fixture/bf16#linear-int8-g64"

    @patch("wilted.transcribe.client.stt_path")
    def test_explicit_alternate_model_reaches_the_daemon_unchanged(self, mock_stt_path):
        mock_stt_path.return_value = self._RESULT

        transcribe_audio(Path("/tmp/test.mp3"), model_name="mlx-community/parakeet-tdt-1.1b")

        assert mock_stt_path.call_args.kwargs["model"] == "mlx-community/parakeet-tdt-1.1b"

    @patch("wilted.transcribe.client.stt_path")
    def test_bf16_failure_is_not_retried_with_float32(self, mock_stt_path):
        """A missing BF16 repo fails the run; it never falls back to float32."""
        mock_stt_path.side_effect = isolated.WorkerError("BF16 weights unavailable")

        with pytest.raises(TranscriptionWorkerError):
            transcribe_audio(Path("/tmp/test.mp3"))

        mock_stt_path.assert_called_once()
        assert mock_stt_path.call_args.kwargs["model"] == "/fixture/bf16"


# ---------------------------------------------------------------------------
# Tier 3: Local Parakeet transcription (transcribe_audio)
# ---------------------------------------------------------------------------


def _canned_result(sentences):
    """Build a speech-stack STT result dict from ``(start, end, text)`` tuples.

    Mirrors ``speech_stack.stt.transcribe``'s return shape: segments are already
    sentence-split, text-stripped, and keyed ``start_s``/``end_s``/``text``.
    """
    return {
        "text": " ".join(t for (_s, _e, t) in sentences),
        "segments": [{"start_s": s, "end_s": e, "text": t} for (s, e, t) in sentences],
    }


class TestTranscribeAudioLocalTier:
    """Tier-3 contract now that transcription runs via the resident speech daemon.

    The three original production bugs (single-shot GPU decode, disabled sentence
    splitting, wrong result attribute) are guarded inside ``speech_stack.stt``.
    Wilted's remaining contract is what it PASSES to the daemon (a bounded
    ``chunk_duration``, ``overlap_duration``, ``sentence_split=True``) and how it
    maps the returned segments — that is what these tests lock down.
    """

    def _run(self, tmp_path, captured, sentences):
        audio = tmp_path / "ep.mp3"
        audio.write_bytes(b"fake-audio")

        def _fake_stt_path(audio_path, *, timeout, **kwargs):
            captured["request"] = {"audio_path": audio_path, **kwargs}
            captured["timeout"] = timeout
            return _canned_result(sentences)

        with patch("wilted.transcribe.client.stt_path", side_effect=_fake_stt_path):
            return transcribe_audio(audio)

    @patch("wilted.transcribe.client.stt_path")
    def test_preserves_tier3_aligned_tokens(self, mock_stt_path):
        mock_stt_path.return_value = {
            "text": "This episode is brought to you by Acme.",
            "segments": [
                {
                    "start_s": 10.0,
                    "end_s": 13.0,
                    "text": "This episode is brought to you by Acme.",
                    "tokens": [
                        {"text": "This", "start_s": 10.0, "end_s": 10.3},
                        {"text": " episode", "start_s": 10.3, "end_s": 11.0},
                    ],
                }
            ],
        }

        segment = transcribe_audio(Path("/tmp/test.mp3"))[0]

        assert segment.tokens is not None
        assert [(token.text, token.start_s, token.end_s) for token in segment.tokens] == [
            ("This", 10.0, 10.3),
            (" episode", 10.3, 11.0),
        ]

    def test_raises_when_worker_returns_no_segments(self, tmp_path):
        """Empty output still raises TranscriptionError (unchanged contract)."""
        captured: dict = {}
        with pytest.raises(TranscriptionError, match="produced no segments"):
            self._run(tmp_path, captured, [])


class TestTranscribeAudioExceptionContract:
    """Every daemon STT failure re-raises as a TranscriptionError subclass (INV-6).

    M2 daemon cutover: the daemon is the ONLY tier-3 route, so every failure —
    including a down/unreachable daemon (``DaemonUnavailable``) — comes back from
    ``client.stt_path`` and must map through the SAME except-ladder that used to
    catch the isolated spawn path's errors. ``speech_stack.client`` re-exports the
    identical ``isolated.*`` classes, so constructing them via ``isolated.*`` here
    (as the daemon transport would reconstruct and raise them) is equivalent to
    using ``client.*``. All existing ``except TranscriptionError`` handlers keep
    catching a tier-3 GPU crash / timeout / worker error / down daemon, while
    callers that care can distinguish the cause.
    """

    @pytest.mark.parametrize(
        ("daemon_exc", "mapped"),
        [
            (isolated.Timeout("worker timed out after 1800s"), TranscriptionTimeout),
            (isolated.GpuAborted("worker died: SIGABRT (Metal fault)"), TranscriptionAborted),
            (isolated.GpuSegfault("worker died: SIGSEGV (segfault)"), TranscriptionAborted),
            (isolated.WorkerError("worker failed: ValueError: boom"), TranscriptionWorkerError),
            (client.ConnectionLost("broker exited"), TranscriptionWorkerError),
            (client.DaemonUnavailable("no broker at socket"), TranscriptionError),
        ],
    )
    def test_daemon_error_maps_to_transcription_subclass(self, daemon_exc, mapped):
        with patch("wilted.transcribe.client.stt_path", side_effect=daemon_exc):
            with pytest.raises(mapped) as excinfo:
                transcribe_audio(Path("/tmp/test.mp3"), wait_for_service=False)
        # Mapped subclass is still a TranscriptionError, so existing handlers catch it.
        assert isinstance(excinfo.value, TranscriptionError)
        # Original error is chained and its message is surfaced.
        assert excinfo.value.__cause__ is daemon_exc
        assert str(daemon_exc) in str(excinfo.value)

    def test_wait_failure_subclasses_are_transcription_errors(self):
        assert issubclass(TranscriptionEpisodeFault, TranscriptionError)
        assert issubclass(TranscriptionServiceUnavailable, TranscriptionError)

    def test_base_isolated_error_maps_to_base_transcription_error(self):
        """Any other IsolatedError falls back to the base TranscriptionError."""
        exc = isolated.IsolatedError("some other isolation failure")
        with patch("wilted.transcribe.client.stt_path", side_effect=exc):
            with pytest.raises(TranscriptionError) as excinfo:
                transcribe_audio(Path("/tmp/test.mp3"))
        # Not one of the specific subclasses.
        assert type(excinfo.value) is TranscriptionError
        assert excinfo.value.__cause__ is exc

    def test_daemon_down_is_never_masked_by_a_spawn_retry(self):
        """INV-6: a down daemon must surface as a TranscriptionError, NOT be
        silently retried via an isolated spawn (there is no fallback anymore)."""
        with (
            patch("wilted.transcribe.client.stt_path", side_effect=client.DaemonUnavailable("gone")),
            patch(
                "wilted.transcribe.isolated.run",
                side_effect=AssertionError("isolated.run must never be called — no spawn fallback"),
            ),
        ):
            with pytest.raises(TranscriptionError):
                transcribe_audio(Path("/tmp/test.mp3"), wait_for_service=False)


# ---------------------------------------------------------------------------
# Tier 3: daemon-only (M2 daemon cutover — no selector, no spawn fallback)
# ---------------------------------------------------------------------------


class TestTranscribeAudioDaemonOnly:
    """The daemon is the ONLY tier-3 STT route; there is no env selector anymore.

    Locks down the daemon seam itself: routing through ``client.stt_path`` with
    the expected params and a byte-identical result mapping. Typed-error fidelity
    (a real GPU crash or a down daemon surfacing the matching TranscriptionError
    subclass, INV-6) is covered by ``TestTranscribeAudioExceptionContract`` above.
    """

    _RESULT = {
        "text": "Hello daemon.",
        "segments": [{"start_s": 0.0, "end_s": 2.0, "text": "Hello daemon."}],
    }

    def test_routes_through_client_stt_path(self, tmp_path):
        audio = tmp_path / "ep.mp3"
        audio.write_bytes(b"fake")

        captured: dict = {}

        def _fake_stt_path(audio_path, **kwargs):
            captured["audio_path"] = audio_path
            captured["kwargs"] = kwargs
            return self._RESULT

        with (
            patch("wilted.transcribe.client.stt_path", side_effect=_fake_stt_path),
            patch(
                "wilted.transcribe.isolated.run",
                side_effect=AssertionError("isolated.run must never run — no spawn fallback (M2)"),
            ),
        ):
            segments = transcribe_audio(audio)

        assert [(s.start_s, s.end_s, s.text) for s in segments] == [(0.0, 2.0, "Hello daemon.")]
        assert captured["audio_path"] == str(audio)
        assert captured["kwargs"]["model"] == "/fixture/bf16"
        assert captured["kwargs"]["chunk_duration"] == 120.0
        assert captured["kwargs"]["overlap_duration"] == 15.0
        assert captured["kwargs"]["sentence_split"] is True
        assert "audio_path" not in captured["kwargs"]  # rides positionally only

    def test_legacy_backend_selector_is_inert(self, tmp_path, monkeypatch):
        """A legacy selector cannot bypass the mandatory daemon route."""
        audio = tmp_path / "ep.mp3"
        audio.write_bytes(b"fake")
        # Construct the retired name so the source-policy grep remains clean:
        # M5 requires both zero live selector references and proof that an old
        # value inherited from a user's environment cannot change routing.
        monkeypatch.setenv("WILTED_" + "STT_BACKEND", "isolated")

        with patch("wilted.transcribe.client.stt_path", return_value=self._RESULT) as mock_stt_path:
            transcribe_audio(audio)

        mock_stt_path.assert_called_once()


class TestCohereTranscriptionContract:
    """Cohere 2B Q4 passes through unchanged, pins provenance, and never falls back."""

    _COHERE_RESULT = {
        "text": "Welcome back to the show.",
        "model": COHERE_TRANSCRIBE_2_0_Q4_MODEL,
        "model_revision": COHERE_TRANSCRIBE_2_0_Q4_REVISION,
        "backend": "cohere",
        "token_kind": "word",
        "segments": [
            {
                "start_s": 1.2,
                "end_s": 3.4,
                "text": "Welcome back to the show.",
                "tokens": [
                    {"text": " Welcome", "start_s": 1.2, "end_s": 1.6},
                    {"text": " back", "start_s": 1.6, "end_s": 2.0},
                    {"text": " to", "start_s": 2.0, "end_s": 2.3},
                    {"text": " the", "start_s": 2.3, "end_s": 2.6},
                    {"text": " show.", "start_s": 2.6, "end_s": 3.4},
                ],
            }
        ],
    }

    def test_cohere_id_passes_through_without_parakeet_snapshot_or_hf_lookup(self, cached_weights):
        assert _daemon_model(COHERE_TRANSCRIBE_2_0_Q4_MODEL) == "cohere-transcribe-2.0-q4"
        cached_weights.assert_not_called()

    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_request_uses_sentence_cues_only_and_verifies_pinned_provenance(
        self, mock_stt_path, cached_weights
    ):
        mock_stt_path.return_value = self._COHERE_RESULT

        segments = transcribe_audio(Path("/tmp/cohere.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)

        mock_stt_path.assert_called_once()
        assert mock_stt_path.call_args.kwargs["model"] == COHERE_TRANSCRIBE_2_0_Q4_MODEL
        cached_weights.assert_not_called()
        assert len(segments) == 1
        assert (segments[0].start_s, segments[0].end_s, segments[0].text) == (
            1.2,
            3.4,
            "Welcome back to the show.",
        )
        assert segments[0].tokens is None, "Cohere per-word timings are never decoded"

    @pytest.mark.parametrize(
        "bad_tokens",
        [[{"text": " Welcome", "start_s": 1.2}], "not a list", [None], [{"start_s": 1}]],
    )
    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_malformed_token_data_cannot_fail_valid_sentence_cues(
        self, mock_stt_path, bad_tokens, cached_weights
    ):
        reply = {**self._COHERE_RESULT, "segments": [{**self._COHERE_RESULT["segments"][0], "tokens": bad_tokens}]}
        mock_stt_path.return_value = reply

        segments = transcribe_audio(Path("/tmp/cohere.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)

        assert [(s.start_s, s.end_s, s.text) for s in segments] == [(1.2, 3.4, "Welcome back to the show.")]

    @patch("wilted.transcribe.client.stt_path")
    def test_parakeet_still_decodes_tokens_and_rejects_malformed_ones(self, mock_stt_path, cached_weights):
        good = {"segments": [{"start_s": 0.0, "end_s": 1.0, "text": "Hi", "tokens": [
            {"text": " Hi", "start_s": 0.0, "end_s": 1.0}]}]}
        mock_stt_path.return_value = good
        parsed = transcribe_audio(Path("/tmp/p.mp3"), model_name=PARAKEET_TDT_0_6B_V3_MODEL)
        assert parsed[0].tokens is not None and parsed[0].tokens[0].text == " Hi"
        mock_stt_path.return_value = {"segments": [{"start_s": 0.0, "end_s": 1.0, "text": "Hi", "tokens": [
            {"text": " Hi", "start_s": 0.0}]}]}
        with pytest.raises(KeyError):
            transcribe_audio(Path("/tmp/p.mp3"), model_name=PARAKEET_TDT_0_6B_V3_MODEL)

    @pytest.mark.parametrize(
        ("full_text", "segment_texts"),
        [
            ("First sentence. Second sentence.", ["First sentence."]),
            ("First sentence.", ["First sentence.", "Invented sentence."]),
            ("First sentence. Second sentence.", ["Second sentence.", "First sentence."]),
            (None, ["First sentence."]),
        ],
    )
    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_segments_must_account_for_every_word_of_the_reply_text(
        self, mock_stt_path, full_text, segment_texts, cached_weights
    ):
        reply = {**self._COHERE_RESULT, "segments": [
            {"start_s": float(i), "end_s": float(i) + 0.9, "text": text} for i, text in enumerate(segment_texts)]}
        if full_text is None:
            reply.pop("text")
        else:
            reply["text"] = full_text
        mock_stt_path.return_value = reply
        with pytest.raises(CohereUntimedTranscript):
            transcribe_audio(Path("/tmp/cohere.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)

    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_whitespace_differences_between_text_and_segments_are_not_a_mismatch(
        self, mock_stt_path, cached_weights
    ):
        reply = {**self._COHERE_RESULT, "text": " First   sentence.\n Second sentence. ", "segments": [
            {"start_s": 0.0, "end_s": 1.0, "text": "First sentence."},
            {"start_s": 1.0, "end_s": 2.0, "text": "Second  sentence."},
        ]}
        mock_stt_path.return_value = reply
        assert len(transcribe_audio(Path("/tmp/c.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)) == 2

    @pytest.mark.parametrize(
        ("bad_model", "bad_revision"),
        [
            (COHERE_TRANSCRIBE_2_0_Q4_MODEL, "0000000000000000000000000000000000000000"),
            (COHERE_TRANSCRIBE_2_0_Q4_MODEL, None),
            (PARAKEET_TDT_0_6B_V3_MODEL, COHERE_TRANSCRIBE_2_0_Q4_REVISION),
            (None, COHERE_TRANSCRIBE_2_0_Q4_REVISION),
        ],
    )
    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_rejects_mismatched_model_or_revision(self, mock_stt_path, bad_model, bad_revision):
        payload = {
            **self._COHERE_RESULT,
            "model": bad_model,
            "model_revision": bad_revision,
        }
        mock_stt_path.return_value = payload

        with pytest.raises(TranscriptionError, match="unexpected model provenance"):
            transcribe_audio(Path("/tmp/cohere.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)

        mock_stt_path.assert_called_once()

    @pytest.mark.parametrize(
        "daemon_message",
        [
            "cohere_runtime_missing: Cohere worker venv absent",
            "cohere_assets_missing: weights not found",
            "cohere_assets_invalid: sha256 mismatch on model.safetensors",
            "cohere_worker_failed: child exited 1",
            "cohere_unknown_model: cohere-transcribe-9",
        ],
    )
    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_daemon_errors_surface_recovery_guidance_and_never_fallback(
        self, mock_stt_path, cached_weights, daemon_message
    ):
        mock_stt_path.side_effect = isolated.WorkerError(daemon_message)

        with pytest.raises(TranscriptionWorkerError) as excinfo:
            transcribe_audio(Path("/tmp/cohere.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)

        if daemon_message.startswith(("cohere_assets_missing", "cohere_assets_invalid")):
            # No in-app downloader: the guidance names the exact install command.
            assert "install cohere-transcribe-2.0-q4" in str(excinfo.value)
            assert "~/.venvs/speech/bin/python -m speech_stack.model_assets" in str(excinfo.value)
        else:
            assert "Tools & Models" in str(excinfo.value)
        mock_stt_path.assert_called_once()
        assert mock_stt_path.call_args.kwargs["model"] == COHERE_TRANSCRIBE_2_0_Q4_MODEL
        cached_weights.assert_not_called()

    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_text_with_no_segments_raises_the_typed_untimed_error(self, mock_stt_path, cached_weights):
        mock_stt_path.return_value = {**self._COHERE_RESULT, "segments": []}
        assert self._COHERE_RESULT["text"]
        with pytest.raises(CohereUntimedTranscript):
            transcribe_audio(Path("/tmp/cohere.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)

    @patch("wilted.transcribe.client.stt_path")
    def test_cohere_whole_file_empty_reply_is_a_failure(self, mock_stt_path, cached_weights):
        mock_stt_path.return_value = {**self._COHERE_RESULT, "segments": []}
        with pytest.raises(TranscriptionError, match="no segments"):
            transcribe_audio(Path("/tmp/cohere.mp3"), model_name=COHERE_TRANSCRIBE_2_0_Q4_MODEL)
