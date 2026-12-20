"""Cohere 2B Q4 worker contract: pass-through, provenance, cache binding, word-level timing."""
from __future__ import annotations
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from dataclasses import dataclass
from pathlib import Path
from unittest import mock
from wilted_worker import cohere_timing as _worker_cohere_timing
from wilted_worker import constants as _worker_constants
from wilted_worker import cue_timing as _worker_cue_timing
from wilted_worker import cut_support as _worker_cut_support
from wilted_worker import labelled_outcome as _worker_labelled_outcome
from wilted_worker import stt_refill as _worker_stt_refill
from wilted_worker import transcript_sources as _worker_transcript_sources
from worker_test_support import *
from worker_test_fake_llm import *
from worker_test_fake_ads import *


@dataclass
class WordToken:
    text: str
    start_s: float
    end_s: float


@dataclass
class WordTimedSegment:
    start_s: float
    end_s: float
    text: str
    tokens: tuple[WordToken, ...] | None = None


class CohereModelPipelineTests(unittest.TestCase):
    """Cohere 2B Q4 worker, cache-revision, error-mapping, and word-token timing contract."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="wilted-cohere-pipeline-")
        self.addCleanup(self.temporary.cleanup)
        self.audio = Path(REPO_ROOT / "Producer" / "Workers" / "test_wilted_pipeline.py")

    def _cohere_word_segments(self) -> list[WordTimedSegment]:
        return [
            WordTimedSegment(
                start_s=0.5,
                end_s=2.4,
                text="Welcome back everyone.",
                tokens=(
                    WordToken(" Welcome", 0.5, 1.0),
                    WordToken(" back", 1.0, 1.5),
                    WordToken(" everyone.", 1.5, 2.4),
                ),
            ),
            WordTimedSegment(
                start_s=2.6,
                end_s=5.0,
                text="Today we discuss audio.",
                tokens=(
                    WordToken(" Today", 2.6, 3.1),
                    WordToken(" we", 3.1, 3.4),
                    WordToken(" discuss", 3.4, 4.1),
                    WordToken(" audio.", 4.1, 5.0),
                ),
            ),
        ]

    def test_cohere_id_is_in_aligned_models_and_builds_word_level_cue_timing(self):
        self.assertIn("cohere-transcribe-2.0-q4", wp.ALIGNED_STT_MODELS)
        self.assertEqual(
            wp.ALIGNED_STT_COHERE_REVISION,
            "46ce3bb1af85663f7e4fdb051325b734f49a3a26",
        )
        segments = self._cohere_word_segments()
        calls: list[str] = []
        install_fake_wilted(transcriptions={wp.ALIGNED_STT_COHERE_MODEL: segments})
        sys.modules["wilted.transcribe"].transcribe_audio = (
            lambda _path, model_name, **_: calls.append(model_name) or segments
        )
        request = {
            "protocolVersion": 2,
            "adStage": "transcript",
            "audioPath": str(self.audio),
            "workDir": self.temporary.name,
            "removeAds": False,
            "sourceHash": "sha256:cohere-source",
            "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
            "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
        }
        with mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0), \
                redirect_stderr(io.StringIO()) as progress:
            stage = wp.run(request)

        self.assertEqual(stage["adStage"], "transcript")
        self.assertEqual(calls, [wp.ALIGNED_STT_COHERE_MODEL])
        self.assertIn("transcript.stt.model.cohere", progress.getvalue())
        cues = json.loads(Path(stage["labellerCuesPath"]).read_text(encoding="utf-8"))
        self.assertEqual(
            [(cue["start"], cue["end"], cue["text"]) for cue in cues],
            [
                (0.5, 2.4, "Welcome back everyone."),
                (2.6, 5.0, "Today we discuss audio."),
            ],
        )

        # Cut stage reuses the revision-bound Cohere cache entry and produces exact cues.
        cut_request = {
            **request,
            "adStage": "cut",
            "removeAds": True,
            "outputPath": str(Path(self.temporary.name) / "cut.mp3"),
            "labelledBreaks": [],
            "labellerCuesDigest": stage["labellerCuesDigest"],
        }
        clean_audit = {
            "adEngine": "labelled",
            "incompleteError": None,
            "warning": None,
            "unresolvedIds": [],
            "heldSpans": [],
        }
        with mock.patch.object(_worker_cut_support, "preflight_cut_tools"), \
                mock.patch.object(_worker_labelled_outcome, "cut_from_labelled_breaks") as cut_mock, \
                mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0), \
                redirect_stderr(io.StringIO()):
            cut_mock.return_value = (self.audio, [], [], [], clean_audit)
            cut_result = wp.run(cut_request)

        self.assertEqual(calls, [wp.ALIGNED_STT_COHERE_MODEL], "cut stage must hit the Cohere cache")
        self.assertEqual(
            cut_result["cues"],
            [
                {"startSeconds": 0.5, "endSeconds": 2.4, "text": "Welcome back everyone."},
                {"startSeconds": 2.6, "endSeconds": 5.0, "text": "Today we discuss audio."},
            ],
        )

    def test_cohere_word_tokens_with_leading_spaces_join_only_true_continuations(self):
        # Whole-word tokens with one leading space stay untouched; an unspaced
        # fragment contiguous with the previous word still reattaches cleanly.
        whole_words = self._cohere_word_segments()
        joined = _worker_cue_timing.join_split_words(whole_words)
        self.assertEqual(
            [(seg.start_s, seg.end_s, seg.text) for seg in joined],
            [(0.5, 2.4, "Welcome back everyone."), (2.6, 5.0, "Today we discuss audio.")],
        )

    def test_cohere_errors_and_revision_mismatch_fail_clearly_without_parakeet_fallback(self):
        cases = [
            ("cohere_runtime_missing: no venv", "cohere-runtime-missing"),
            ("cohere_assets_missing: missing weights", "cohere-assets-missing"),
            ("cohere_assets_invalid: corrupt tensor", "cohere-assets-invalid"),
            ("cohere_worker_failed: worker crashed", "cohere-worker-failed"),
            ("cohere_unknown_model: cohere-transcribe-9", "cohere-unknown-model"),
            (
                "Cohere 2B Q4 returned unexpected model provenance (model='cohere-transcribe-2.0-q4', revision='bad')",
                "cohere-provenance-mismatch",
            ),
        ]
        for message, expected_code in cases:
            with self.subTest(code=expected_code):
                calls: list[str] = []
                install_fake_wilted()

                def failing_transcribe(_path, model_name, **_):
                    calls.append(model_name)
                    raise RuntimeError(message)

                sys.modules["wilted.transcribe"].transcribe_audio = failing_transcribe
                request = {
                    "protocolVersion": 2,
                    "adStage": "transcript",
                    "audioPath": str(self.audio),
                    "workDir": self.temporary.name,
                    "sourceHash": f"sha256:{expected_code}",
                    "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
                    "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
                }
                with mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0), \
                        redirect_stderr(io.StringIO()), \
                        self.assertRaises(wp.WorkerError) as raised:
                    wp.run(request)

                self.assertEqual(raised.exception.code, expected_code)
                if expected_code in ("cohere-assets-missing", "cohere-assets-invalid"):
                    # Wilted has no in-app downloader: the text names the exact install command.
                    self.assertIn(
                        "~/.venvs/speech/bin/python -m speech_stack.model_assets install cohere-transcribe-2.0-q4",
                        str(raised.exception))
                    self.assertNotIn("Download or Retry", str(raised.exception))
                elif expected_code != "cohere-provenance-mismatch":
                    self.assertIn("Tools & Models", str(raised.exception))
                self.assertEqual(calls, [wp.ALIGNED_STT_COHERE_MODEL])

    def test_cohere_speech_wait_faults_map_before_generic_cohere_stt_failed(self):
        class TranscriptionEpisodeFault(RuntimeError):
            pass

        class TranscriptionServiceUnavailable(RuntimeError):
            pass

        cases = [
            (
                TranscriptionEpisodeFault("3 culprit faults"),
                "speech-episode-fault",
                "The speech model fails on this episode's audio",
            ),
            (
                TranscriptionServiceUnavailable("wait budget exhausted"),
                "speech-service-unavailable",
                "The speech service did not recover within 30 minutes",
            ),
        ]
        for exc, expected_code, expected_message in cases:
            with self.subTest(code=expected_code):
                install_fake_wilted()
                sys.modules["wilted.transcribe"].TranscriptionEpisodeFault = TranscriptionEpisodeFault
                sys.modules["wilted.transcribe"].TranscriptionServiceUnavailable = TranscriptionServiceUnavailable
                sys.modules["wilted.transcribe"].transcribe_audio = mock.Mock(side_effect=exc)
                request = {
                    "protocolVersion": 2,
                    "adStage": "transcript",
                    "audioPath": str(self.audio),
                    "workDir": self.temporary.name,
                    "sourceHash": f"sha256:{expected_code}",
                    "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
                    "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
                }
                with mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0), \
                        redirect_stderr(io.StringIO()), \
                        self.assertRaises(wp.WorkerError) as raised:
                    wp.run(request)
                self.assertEqual(raised.exception.code, expected_code)
                self.assertEqual(str(raised.exception), expected_message)

    # A Cohere job now probes the audio to check its cue timing; this fixture file is not real audio.
    @mock.patch.object(_worker_cue_timing, "probe_duration", new=lambda *_a, **_k: 10.0)
    def test_cohere_cache_binds_revision_while_parakeet_cache_and_legacy_records_stay_isolated(self):
        cache_dir = Path(self.temporary.name) / "wilted-pipeline" / "aligned-stt-cache"
        source_hash = "sha256:shared-episode"
        base_request = {
            "audioPath": str(self.audio),
            "workDir": self.temporary.name,
            "removeAds": False,
            "transcriptPolicy": "alwaysTranscribe",
            "sourceHash": source_hash,
        }

        # 1. Parakeet cache key and record shape stay unchanged (no modelRevision).
        parakeet_request = {**base_request, "alignedTranscriptModel": wp.ALIGNED_STT_MODEL}
        expected_parakeet_digest = wp.sha256(
            f"{_worker_transcript_sources.ALIGNED_STT_CACHE_SCHEMA_VERSION}\0{source_hash}\0{wp.ALIGNED_STT_MODEL}".encode()
        ).hexdigest()
        parakeet_path = wp._aligned_cache_path(cache_dir, source_hash, wp.ALIGNED_STT_MODEL)
        self.assertEqual(parakeet_path.name, f"{expected_parakeet_digest}.json")

        calls: list[str] = []
        install_fake_wilted()
        sys.modules["wilted.transcribe"].transcribe_audio = (
            lambda _path, model_name, **_: calls.append(model_name) or [FakeSegment(0.0, 1.0, f"from {model_name}")]
        )
        with redirect_stderr(io.StringIO()):
            first_parakeet = wp.run(parakeet_request)
        self.assertEqual(first_parakeet["text"], f"from {wp.ALIGNED_STT_MODEL}")
        parakeet_record = json.loads(parakeet_path.read_text(encoding="utf-8"))
        self.assertNotIn("modelRevision", parakeet_record)

        # Parakeet cache entry still loads on a second run without invoking STT.
        with redirect_stderr(io.StringIO()):
            second_parakeet = wp.run(parakeet_request)
        self.assertEqual(second_parakeet["text"], f"from {wp.ALIGNED_STT_MODEL}")
        self.assertEqual(calls, [wp.ALIGNED_STT_MODEL])

        # 2. Cohere cache key includes the pinned revision and writes modelRevision.
        cohere_path = wp._aligned_cache_path(cache_dir, source_hash, wp.ALIGNED_STT_COHERE_MODEL)
        other_rev_path = wp._aligned_cache_path(
            cache_dir, source_hash, wp.ALIGNED_STT_COHERE_MODEL, model_revision="old-revision"
        )
        self.assertNotEqual(cohere_path, parakeet_path)
        self.assertNotEqual(cohere_path, other_rev_path)

        cohere_request = {
            **base_request,
            "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
            "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
        }
        with redirect_stderr(io.StringIO()):
            cohere_result = wp.run(cohere_request)
        self.assertEqual(cohere_result["text"], f"from {wp.ALIGNED_STT_COHERE_MODEL}")
        cohere_record = json.loads(cohere_path.read_text(encoding="utf-8"))
        self.assertEqual(cohere_record["model"], wp.ALIGNED_STT_COHERE_MODEL)
        self.assertEqual(cohere_record["modelRevision"], wp.ALIGNED_STT_COHERE_REVISION)

        # 3. A Cohere record missing or mismatching modelRevision, or a legacy/Parakeet
        # record planted at Cohere's cache path, is discarded and never read as Cohere output.
        rejected_records = [
            {"schemaVersion": _worker_transcript_sources.ALIGNED_STT_CACHE_SCHEMA_VERSION,
             "sourceHash": source_hash, "model": wp.ALIGNED_STT_COHERE_MODEL,
             "segments": [{"text": "missing-revision", "start_s": 0.0, "end_s": 1.0}]},
            {"schemaVersion": _worker_transcript_sources.ALIGNED_STT_CACHE_SCHEMA_VERSION,
             "sourceHash": source_hash, "model": wp.ALIGNED_STT_COHERE_MODEL, "modelRevision": "stale-rev",
             "segments": [{"text": "wrong-revision", "start_s": 0.0, "end_s": 1.0}]},
            {"schemaVersion": _worker_transcript_sources.ALIGNED_STT_CACHE_SCHEMA_VERSION,
             "sourceHash": source_hash, "model": wp.ALIGNED_STT_MODEL,
             "segments": [{"text": "parakeet-planted", "start_s": 0.0, "end_s": 1.0}]},
            {"schemaVersion": _worker_transcript_sources.ALIGNED_STT_CACHE_SCHEMA_VERSION,
             "sourceHash": source_hash,
             "segments": [{"text": "unidentified-legacy", "start_s": 0.0, "end_s": 1.0}]},
        ]
        for bad_record in rejected_records:
            calls.clear()
            cohere_path.write_text(json.dumps(bad_record), encoding="utf-8")
            with redirect_stderr(io.StringIO()):
                refreshed = wp.run(cohere_request)
            self.assertEqual(calls, [wp.ALIGNED_STT_COHERE_MODEL])
            self.assertEqual(refreshed["text"], f"from {wp.ALIGNED_STT_COHERE_MODEL}")
            repaired = json.loads(cohere_path.read_text(encoding="utf-8"))
            self.assertEqual(repaired["modelRevision"], wp.ALIGNED_STT_COHERE_REVISION)

    def test_pre_change_parakeet_cache_file_still_loads_without_transcribing(self):
        """A record written by the pre-Cohere worker (literal name and shape) is still reused."""
        cache_dir = Path(self.temporary.name) / "wilted-pipeline" / "aligned-stt-cache"
        cache_dir.mkdir(parents=True)
        # Name and body are the pre-change format: sha256("6\0sha256:legacy-episode\0<model>") and no modelRevision.
        legacy = cache_dir / "30fe9fde447e762ae905518a8c21cee6ddf618b9b854d23aefe9a7523b9bc8dd.json"
        legacy.write_text(json.dumps({
            "schemaVersion": 6,
            "sourceHash": "sha256:legacy-episode",
            "model": "mlx-community/parakeet-tdt-0.6b-v3",
            "segments": [{"text": "from the old cache", "start_s": 0.0, "end_s": 1.0}],
        }), encoding="utf-8")
        self.assertEqual(_worker_transcript_sources.ALIGNED_STT_CACHE_SCHEMA_VERSION, 6)
        calls: list[str] = []
        install_fake_wilted()
        sys.modules["wilted.transcribe"].transcribe_audio = (
            lambda _path, model_name, **_: calls.append(model_name) or [FakeSegment(0.0, 1.0, "fresh")]
        )
        with redirect_stderr(io.StringIO()):
            result = wp.run({
                "audioPath": str(self.audio), "workDir": self.temporary.name, "removeAds": False,
                "transcriptPolicy": "alwaysTranscribe", "sourceHash": "sha256:legacy-episode",
                "alignedTranscriptModel": wp.ALIGNED_STT_MODEL,
            })
        self.assertEqual(calls, [])
        self.assertEqual(result["text"], "from the old cache")
        self.assertTrue(legacy.exists())

    # -- Cohere jobs run no gap refill; the main pass must place every word in a timed cue --

    def _counted_job(self, model: str, segments, *, duration: float = 30.0):
        """Run the real worker transcript stage against a counting double at the daemon boundary.

        Returns (result, daemon_calls, crop_requests). A crop request is one ffmpeg cut of a window.
        """
        daemon_calls: list[str] = []
        install_fake_wilted()

        def transcribe(_path, model_name, **_):
            daemon_calls.append(model_name)
            return segments if len(daemon_calls) == 1 else []

        sys.modules["wilted.transcribe"].transcribe_audio = transcribe
        request = {
            "protocolVersion": 2, "adStage": "transcript", "audioPath": str(self.audio),
            "workDir": self.temporary.name, "removeAds": False, "sourceHash": f"sha256:{model[:6]}-{id(segments)}",
            "alignedTranscriptModel": model,
        }
        if model == wp.ALIGNED_STT_COHERE_MODEL:
            request["alignedTranscriptModelRevision"] = wp.ALIGNED_STT_COHERE_REVISION
        with mock.patch.object(_worker_cue_timing, "probe_duration", return_value=duration), \
                mock.patch.object(_worker_stt_refill.subprocess, "run") as crops, \
                redirect_stderr(io.StringIO()):
            result = wp.run(request)
        return result, daemon_calls, crops.call_count

    def _holey_segments(self):
        # A large hole after the first sentence: exactly what the gap refills would attack.
        return [WordTimedSegment(0.0, 2.0, "Hello there.", (WordToken(" Hello", 0.0, 1.0), WordToken(" there.", 1.0, 2.0)))]

    def test_a_cohere_job_makes_zero_refill_calls_and_zero_crop_requests_while_parakeet_still_does(self):
        refills = ("refill_holes", "refill_short_opening_gaps", "refill_intercue_microgaps")
        wrapped = {name: getattr(_worker_transcript_sources, name) for name in refills}
        counts = {name: 0 for name in refills}

        def counting(name):
            def call(*args, **kwargs):
                counts[name] += 1
                return wrapped[name](*args, **kwargs)
            return call

        patches = [mock.patch.object(_worker_transcript_sources, name, counting(name)) for name in refills]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

        _, cohere_daemon_calls, cohere_crops = self._counted_job(wp.ALIGNED_STT_COHERE_MODEL, self._holey_segments())
        self.assertEqual(cohere_daemon_calls, [wp.ALIGNED_STT_COHERE_MODEL], "only the whole-file decode reaches the daemon")
        self.assertEqual(cohere_crops, 0, "no crop is ever cut")
        self.assertEqual(counts, {name: 0 for name in refills}, "no refill pass is entered")

        _, parakeet_daemon_calls, parakeet_crops = self._counted_job(wp.ALIGNED_STT_MODEL, self._holey_segments())
        self.assertGreater(len(parakeet_daemon_calls), 1, "Parakeet still sends refill crops")
        self.assertGreater(parakeet_crops, 0)
        self.assertGreater(counts["refill_holes"], 0)
        self.assertGreater(counts["refill_short_opening_gaps"], 0)
        self.assertGreater(counts["refill_intercue_microgaps"], 0)

    def _cohere_cache_files(self) -> list[Path]:
        return sorted(Path(self.temporary.name).rglob("aligned-stt-cache/*.json"))

    def test_untimed_cohere_text_fails_the_job_and_publishes_and_caches_nothing(self):
        untimed = [
            WordTimedSegment(0.0, 2.0, "Hello there.", None),
            WordTimedSegment(60.0, 60.0, "Thanks.", None),  # nowhere near a timed cue
        ]
        with self.assertRaises(wp.WorkerError) as raised:
            self._counted_job(wp.ALIGNED_STT_COHERE_MODEL, untimed)
        self.assertEqual(raised.exception.code, "cohere-untimed-transcript")
        self.assertEqual(self._cohere_cache_files(), [], "nothing is cached")
        self.assertEqual(list(Path(self.temporary.name).rglob("*cues*.json")), [], "no cue file is published")

    def test_a_zero_duration_cohere_segment_is_folded_once_with_no_duplicate(self):
        segments = [
            WordTimedSegment(0.0, 2.0, "Hello there.", (WordToken(" Hello", 0.0, 1.0), WordToken(" there.", 1.0, 2.0))),
            WordTimedSegment(2.0, 2.0, "Thanks.", (WordToken(" Thanks.", 2.0, 2.0),)),
        ]
        result, calls, crops = self._counted_job(wp.ALIGNED_STT_COHERE_MODEL, segments, duration=2.0)
        cues = json.loads(Path(result["labellerCuesPath"]).read_text(encoding="utf-8"))
        self.assertEqual([(c["start"], c["end"], c["text"]) for c in cues], [(0.0, 2.0, "Hello there. Thanks.")])
        self.assertIn("cues", Path(result["labellerCuesPath"]).name.lower(), "the cue-file glob used above matches it")
        self.assertEqual((len(calls), crops), (1, 0))
        records = [json.loads(path.read_text(encoding="utf-8")) for path in self._cohere_cache_files()]
        self.assertEqual([[(c["start_s"], c["end_s"], c["text"]) for c in r["segments"]] for r in records],
                         [[(0.0, 2.0, "Hello there. Thanks.")]])

    def test_cohere_folds_in_reply_order_and_never_sorts_first(self):
        timing = _worker_cohere_timing
        # "First." spans 1-2 s; "Second." has zero duration at 1 s and follows it in the reply.
        reply = [WordTimedSegment(1.0, 2.0, "First.", None), WordTimedSegment(1.0, 1.0, "Second.", None)]
        self.assertEqual(timing.cohere_timed_cues(reply), [timing.CohereCue(1.0, 2.0, "First. Second.")])
        # The same words in the opposite reply order stay in that order, not time order.
        reversed_reply = [WordTimedSegment(1.0, 1.0, "Second.", None), WordTimedSegment(1.0, 2.0, "First.", None)]
        self.assertEqual(timing.cohere_timed_cues(reversed_reply), [timing.CohereCue(1.0, 2.0, "Second. First.")])
        # Timed segments whose reply order disagrees with time order cannot keep their order: fail.
        with self.assertRaises(wp.WorkerError) as raised:
            timing.cohere_timed_cues([WordTimedSegment(5.0, 6.0, "Later.", None), WordTimedSegment(1.0, 2.0, "Earlier.", None)])
        self.assertEqual(raised.exception.code, "cohere-untimed-transcript")
        # The pipeline does not sort the reply before the fold either.
        install_fake_wilted()
        sys.modules["wilted.transcribe"].transcribe_audio = lambda _p, model_name, **_: reply
        with redirect_stderr(io.StringIO()):
            segments = _worker_transcript_sources.transcribe_with_daemon(self.audio, wp.ALIGNED_STT_COHERE_MODEL)
        self.assertEqual([(s.start_s, s.end_s, s.text) for s in segments], [(1.0, 2.0, "First. Second.")])

    def test_an_adapter_text_mismatch_fails_the_job_with_the_untimed_code_and_caches_nothing(self):
        install_fake_wilted()

        class CohereUntimedTranscript(RuntimeError):
            pass

        def mismatch(_path, model_name, **_):
            raise CohereUntimedTranscript("segments do not account for the reply text")

        sys.modules["wilted.transcribe"].CohereUntimedTranscript = CohereUntimedTranscript
        sys.modules["wilted.transcribe"].transcribe_audio = mismatch
        request = {
            "audioPath": str(self.audio), "workDir": self.temporary.name, "removeAds": False,
            "transcriptPolicy": "alwaysTranscribe", "sourceHash": "sha256:mismatch",
            "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
            "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
        }
        with mock.patch.object(_worker_cue_timing, "probe_duration", return_value=10.0), \
                redirect_stderr(io.StringIO()), self.assertRaises(wp.WorkerError) as raised:
            wp.run(request)
        self.assertEqual(raised.exception.code, "cohere-untimed-transcript")
        self.assertEqual(self._cohere_cache_files(), [])

    def _cohere_request(self, tag: str, **extra) -> dict:
        request = {
            "audioPath": str(self.audio), "workDir": self.temporary.name, "removeAds": False,
            "transcriptPolicy": "alwaysTranscribe", "sourceHash": f"sha256:{tag}",
            "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
            "alignedTranscriptModelRevision": wp.ALIGNED_STT_COHERE_REVISION,
        }
        request.update(extra)
        return request

    def _run_cohere(self, segments, request, duration):
        install_fake_wilted()
        sys.modules["wilted.transcribe"].transcribe_audio = lambda _p, model_name, **_: segments
        with mock.patch.object(_worker_cue_timing, "probe_duration", return_value=duration), \
                redirect_stderr(io.StringIO()):
            return wp.run(request)

    def test_a_cohere_reply_with_text_and_no_segments_answers_with_the_typed_untimed_code(self):
        import contextlib
        import types

        install_fake_wilted()

        class CohereUntimedTranscript(RuntimeError):
            pass

        def no_segments(_path, model_name, **_):
            raise CohereUntimedTranscript("Transcription produced no segments")

        sys.modules["wilted.transcribe"].CohereUntimedTranscript = CohereUntimedTranscript
        sys.modules["wilted.transcribe"].transcribe_audio = no_segments
        capability = types.ModuleType("wilted.execution_capability")
        capability.execution_capability_scope = lambda **_kwargs: contextlib.nullcontext()
        modules = {"wilted": sys.modules.get("wilted") or types.ModuleType("wilted"),
                   "wilted.execution_capability": capability}
        out = io.StringIO()
        with mock.patch.object(wp.signal, "signal"), mock.patch.object(wp.os, "setpgid"), \
                mock.patch.object(wp.faulthandler, "enable"), \
                mock.patch.dict(sys.modules, modules), \
                mock.patch.object(_worker_cue_timing, "probe_duration", return_value=30.0), \
                mock.patch("sys.stdin", io.StringIO(json.dumps(self._cohere_request("typed-empty")))), \
                mock.patch("sys.stdout", out), redirect_stderr(io.StringIO()):
            wp.main()
        response = json.loads(out.getvalue())
        self.assertFalse(response["ok"])
        self.assertEqual(response["code"], "cohere-untimed-transcript")

    def test_a_cohere_cue_over_swifts_storage_limit_fails_untimed_and_caches_nothing(self):
        limit = _worker_constants.SWIFT_CUE_TEXT_MAX_UTF8_BYTES
        self.assertEqual(limit, 8192)
        for route in ({"removeAds": False}, {"removeAds": True, "adStage": "transcript", "protocolVersion": 2}):
            with self.subTest(route=route):
                too_long = [WordTimedSegment(0.0, 5.0, "a" * (limit + 1), None)]
                with self.assertRaises(wp.WorkerError) as raised:
                    self._run_cohere(too_long, self._cohere_request("limit-over", **route), 30.0)
                self.assertEqual(raised.exception.code, "cohere-untimed-transcript")
                self.assertEqual(self._cohere_cache_files(), [])
        # Multi-byte text is counted in UTF-8 bytes, not characters.
        wide = [WordTimedSegment(0.0, 5.0, "\u00e9" * (limit // 2 + 1), None)]
        with self.assertRaises(wp.WorkerError) as raised:
            self._run_cohere(wide, self._cohere_request("limit-wide"), 30.0)
        self.assertEqual(raised.exception.code, "cohere-untimed-transcript")
        exact = [WordTimedSegment(0.0, 5.0, "a" * limit, None)]
        result = self._run_cohere(exact, self._cohere_request("limit-exact"), 30.0)
        self.assertEqual(len(result["cues"]), 1, "a cue exactly at the limit is stored")

    def test_cohere_timing_beyond_the_audio_fails_on_every_route_and_is_never_reused_from_the_cache(self):
        beyond = [WordTimedSegment(0.0, 10.0, "Fine.", None), WordTimedSegment(65.0, 66.0, "Too late.", None)]
        routes = ({"removeAds": True, "adStage": "transcript", "protocolVersion": 2}, {"removeAds": False})
        for attempt, route in enumerate(routes):
            with self.subTest(route=route):
                with self.assertRaises(wp.WorkerError) as raised:
                    self._run_cohere(beyond, self._cohere_request("beyond", **route), 60.0)
                self.assertEqual(raised.exception.code, "cohere-untimed-transcript")
                self.assertEqual(self._cohere_cache_files(), [], f"attempt {attempt} cached the reply")
        # A reply inside the file, with the cue inside the tail allowance, still works.
        inside = [WordTimedSegment(0.0, 10.0, "Fine.", None), WordTimedSegment(58.0, 61.0, "Close.", None)]
        self.assertEqual(len(self._run_cohere(inside, self._cohere_request("inside"), 60.0)["cues"]), 2)

    def test_a_cached_cohere_cue_that_no_longer_fits_the_audio_is_refused_by_the_same_gate(self):
        good = [WordTimedSegment(0.0, 10.0, "Fine.", None), WordTimedSegment(40.0, 50.0, "Later.", None)]
        self._run_cohere(good, self._cohere_request("poison"), 60.0)
        self.assertEqual(len(self._cohere_cache_files()), 1)
        # The same source reads as a shorter file now: the cached 40-50 s cue no longer fits it.
        with self.assertRaises(wp.WorkerError) as raised:
            self._run_cohere(good, self._cohere_request("poison"), 30.0)
        self.assertEqual(raised.exception.code, "cohere-untimed-transcript")

    def test_the_show_notes_glossary_never_rewrites_cohere_words_but_still_polishes_parakeet(self):
        notes = "Sponsor: Adaptive Security (adaptivesecurity.com). Guest: Leo Laporte."
        spoken = "adaptive security dot com and leo laporte"
        published = {}
        for model in (wp.ALIGNED_STT_COHERE_MODEL, wp.ALIGNED_STT_MODEL):
            segments = [WordTimedSegment(0.0, 2.0, spoken, None)]
            install_fake_wilted()
            sys.modules["wilted.transcribe"].transcribe_audio = lambda _p, model_name, _s=segments, **_: _s
            request = {
                "audioPath": str(self.audio), "workDir": self.temporary.name, "removeAds": False,
                "transcriptPolicy": "alwaysTranscribe", "sourceHash": f"sha256:glossary-{model}",
                "alignedTranscriptModel": model, "episodeNotes": notes,
            }
            if model == wp.ALIGNED_STT_COHERE_MODEL:
                request["alignedTranscriptModelRevision"] = wp.ALIGNED_STT_COHERE_REVISION
            with mock.patch.object(_worker_cue_timing, "probe_duration", return_value=2.0), \
                    redirect_stderr(io.StringIO()):
                published[model] = wp.run(request)["text"]
        self.assertEqual(published[wp.ALIGNED_STT_COHERE_MODEL], spoken, "Cohere's words are published untouched")
        self.assertNotEqual(published[wp.ALIGNED_STT_MODEL], spoken, "Parakeet output is still polished by the notes")

    def test_cohere_timing_rule_pure_function(self):
        timing = _worker_cohere_timing
        timed = WordTimedSegment(0.0, 2.0, "Hello there.", ())
        tail = WordTimedSegment(2.0, 2.0, "Thanks.", None)
        self.assertEqual(
            timing.cohere_timed_cues([timed, tail, WordTimedSegment(1.0, 1.0, "  ", None)]),
            [timing.CohereCue(0.0, 2.0, "Hello there. Thanks.")], "blank text is ignored and tokens are never read")
        # A leading zero-duration segment folds into the next timed cue, text first, order kept.
        self.assertEqual(
            timing.cohere_timed_cues([WordTimedSegment(0.0, 0.0, "Well.", None), WordTimedSegment(1.0, 3.0, "Hello.", None)]),
            [timing.CohereCue(0.0, 3.0, "Well. Hello.")])
        # A cue is never invented for text with no timed home.
        for bad in (
            [tail],
            [],
            [WordTimedSegment(0.0, 2.0, "Hi.", None), WordTimedSegment(30.0, 30.0, "Far away.", None)],
            [WordTimedSegment(0.0, float("nan"), "Not a number.", None)],
            [WordTimedSegment(float("inf"), float("inf"), "Infinite.", None)],
        ):
            with self.assertRaises(wp.WorkerError) as raised:
                timing.cohere_timed_cues(bad)
            self.assertEqual(raised.exception.code, "cohere-untimed-transcript")
        # Parakeet keeps dropping untimed segments exactly as before.
        with redirect_stderr(io.StringIO()):
            self.assertEqual(_worker_transcript_sources._drop_untimed_segments([timed, tail]), [timed])

    def test_cohere_request_must_carry_the_pinned_revision_in_every_stage(self):
        for revision in (None, "", "older-revision"):
            for stage in ("transcript", "cut"):
                with self.subTest(revision=revision, stage=stage):
                    calls: list[str] = []
                    install_fake_wilted()
                    sys.modules["wilted.transcribe"].transcribe_audio = (
                        lambda _p, model_name, **_: calls.append(model_name) or []
                    )
                    request = {
                        "protocolVersion": 2, "adStage": stage, "audioPath": str(self.audio),
                        "workDir": self.temporary.name, "removeAds": stage == "cut",
                        "outputPath": str(Path(self.temporary.name) / "cut.mp3"),
                        "labelledBreaks": [], "labellerCuesDigest": "sha256:x",
                        "sourceHash": "sha256:rev", "alignedTranscriptModel": wp.ALIGNED_STT_COHERE_MODEL,
                    }
                    if revision is not None:
                        request["alignedTranscriptModelRevision"] = revision
                    with mock.patch.object(_worker_cut_support, "preflight_cut_tools"), \
                            redirect_stderr(io.StringIO()), \
                            self.assertRaises(wp.WorkerError) as raised:
                        wp.run(request)
                    self.assertEqual(raised.exception.code, "cohere-revision-mismatch")
                    self.assertEqual(calls, [])
