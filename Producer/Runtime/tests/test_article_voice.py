from __future__ import annotations

import json
import re
import shutil
import stat
import struct
import subprocess
import sys
from pathlib import Path
from types import ModuleType

import pytest

from wilted import article_voice
from wilted.article_voice import ArticleVoiceError, _read_text, _write_m4a_stream, synthesize, voice_availability


def _pcm_silence(samples: int = 2_400) -> bytes:
    return b"\x00\x00\x00\x00" * samples


@pytest.mark.parametrize("british", [False, True])
def test_kokoro_pronounces_clock_letters_and_both_senses_of_live(british: bool) -> None:
    import spacy
    from misaki import en

    # Check the actual English front end without synthesizing audio or downloading a model.
    assert spacy.util.is_package("en_core_web_sm")
    pronounce = en.G2P(british=british)
    text = "1am–3am. Live at 1am. Election results – live. Finally, LIVE: Watch live where we live."
    phones, _ = pronounce(article_voice._spoken_text(text))
    assert phones.count("ˌAˈɛm") == 3
    assert phones.count(".") == 4
    assert phones.count("lˈIv") == 4
    assert phones.count("lˈɪv") == 1

    watch, _ = pronounce("Watch")
    for headline in ("[Watch live] City council votes.", "[Watch live at 1am.", "[Watch live](https://example.org)"):
        spoken, _ = pronounce(article_voice._spoken_text(headline))
        assert f"{watch} lˈIv" in spoken, headline


def test_broadcast_cues_preserve_bracketed_words_and_leave_other_links_alone() -> None:
    assert article_voice._spoken_text("[News] [Watch live] Read [the report](https://example.org).") == (
        "[News] (Watch [live](/lˈIv/)) Read [the report](https://example.org)."
    )
    assert article_voice._spoken_text("[Watch live](https://example.org)") == "(Watch [live](/lˈIv/))"
    assert article_voice._spoken_text("[Where we live]") == "[Where we live]"


def test_speech_cues_respect_times_and_word_boundaries() -> None:
    assert article_voice._spoken_text("1am–12PM, 1:30Am, 2:05pm, 9:00AM.") == (
        "1 A.M to 12 P.M, 1 30 A.M, 2 oh 5 P.M, 9 A.M ."
    )
    unchanged = "I am where we live: we live from day to day. Live and let live. Alive, delivery, x1am, 13am, 1amp."
    assert article_voice._spoken_text(unchanged) == unchanged
    assert article_voice._spoken_text("Live coverage. Election results live: watch it live.") == (
        "[live](/lˈIv/) coverage. Election results [live](/lˈIv/): watch it [live](/lˈIv/)."
    )


def test_speech_cues_cannot_push_a_valid_request_over_the_byte_limit(monkeypatch) -> None:
    text = "Watch live at 1am."
    monkeypatch.setattr(article_voice, "_MAX_TEXT_BYTES", len(text.encode("utf-8")))
    assert article_voice._spoken_text(text) == text


def test_availability_reports_only_approved_kokoro_voices(monkeypatch) -> None:
    assert voice_availability("kokoro-af-heart")
    with pytest.raises(ArticleVoiceError, match="unsupported_voice"):
        voice_availability("casey-kasem")
    with pytest.raises(ArticleVoiceError, match="unsupported_voice"):
        voice_availability("af_heart")
    with pytest.raises(ArticleVoiceError, match="unsupported_voice"):
        voice_availability("kokoro-af-unknown")

    monkeypatch.setitem(sys.modules, "speech_stack", None)
    with pytest.raises(ArticleVoiceError, match="missing_runtime"):
        voice_availability("kokoro-af-heart")


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="ffmpeg is required by the local article media path")
@pytest.mark.parametrize("system_alias", [False, True])
def test_synthesis_streams_pcm_through_real_writer_seam(tmp_path: Path, system_alias: bool) -> None:
    output = tmp_path / "private" / "story.m4a"
    if system_alias:
        canonical = output.resolve()
        if sys.platform != "darwin" or not canonical.is_relative_to("/private/var"):
            pytest.skip("requires the macOS system temporary directory")
        output = Path("/var") / canonical.relative_to("/private/var")

    observed: dict[str, object] = {}

    def fake_pcm_stream(text: str, voice: str, lang_code: str):
        observed["text"] = text
        observed["voice"] = voice
        observed["lang_code"] = lang_code
        yield _pcm_silence(1_200)
        yield _pcm_silence(1_200)

    events: list[tuple[str, float | None]] = []
    article_body = "  Private   article   text. \nWatch  live at 1am. "
    sample_rate, duration_ms = synthesize(
        article_body,
        "kokoro-af-heart",
        output,
        pcm_stream=fake_pcm_stream,
        progress=lambda stage, fraction: events.append((stage, fraction)),
    )

    assert observed == {
        "text": "Private article text. Watch [live](/lˈIv/) at 1 A.M .", "voice": "af_heart", "lang_code": "a"
    }
    assert sample_rate == 24_000
    assert 80 <= duration_ms <= 120
    assert output.read_bytes()[4:8] == b"ftyp"
    assert stat.S_IMODE(output.stat().st_mode) == 0o600
    assert ("loading", 0.05) in events
    assert ("synthesizing", 0.1) in events
    assert ("synthesizing", None) in events
    assert ("saving", 0.95) in events
    assert ("ready", 1.0) in events
    assert "Private" not in repr(events)
    assert "article" not in repr(events)


def test_daemon_unavailable_and_missing_import_map_to_missing_runtime(monkeypatch, tmp_path: Path) -> None:
    class FakeDaemonUnavailable(Exception):
        pass

    fake_client = ModuleType("speech_stack.client")
    fake_client.DaemonUnavailable = FakeDaemonUnavailable

    def unavailable_stream(_text: str, *, voice: str, lang_code: str):
        raise FakeDaemonUnavailable("socket absent")
        yield b""  # pragma: no cover

    fake_client.tts_stream = unavailable_stream
    fake_package = ModuleType("speech_stack")
    fake_package.client = fake_client
    monkeypatch.setitem(sys.modules, "speech_stack", fake_package)
    monkeypatch.setitem(sys.modules, "speech_stack.client", fake_client)

    with pytest.raises(ArticleVoiceError, match="missing_runtime"):
        synthesize("Article text.", "kokoro-af-heart", tmp_path / "story.m4a")

    monkeypatch.setitem(sys.modules, "speech_stack", None)
    with pytest.raises(ArticleVoiceError, match="missing_runtime"):
        synthesize("Article text.", "kokoro-af-heart", tmp_path / "story.m4a")


def test_daemon_error_maps_to_synthesis_failed_and_keeps_previous_file(monkeypatch, tmp_path: Path) -> None:
    output = tmp_path / "story.m4a"
    output.write_bytes(b"previous-complete-audio")

    class FakeDaemonUnavailable(Exception):
        pass

    fake_client = ModuleType("speech_stack.client")
    fake_client.DaemonUnavailable = FakeDaemonUnavailable

    def failing_stream(_text: str, *, voice: str, lang_code: str):
        raise RuntimeError("private article text must not be logged")
        yield b""  # pragma: no cover

    fake_client.tts_stream = failing_stream
    fake_package = ModuleType("speech_stack")
    fake_package.client = fake_client
    monkeypatch.setitem(sys.modules, "speech_stack", fake_package)
    monkeypatch.setitem(sys.modules, "speech_stack.client", fake_client)

    def fail_if_written(_path: Path, chunks, _progress) -> tuple[int, int]:
        next(iter(chunks))
        pytest.fail("audio must not be written after daemon failure")

    events: list[tuple[str, float | None]] = []
    with pytest.raises(ArticleVoiceError, match="synthesis_failed"):
        synthesize(
            "private article body",
            "kokoro-af-heart",
            output,
            audio_writer=fail_if_written,
            progress=lambda stage, fraction: events.append((stage, fraction)),
        )

    assert output.read_bytes() == b"previous-complete-audio"
    assert not list(tmp_path.glob(".story.m4a.*.m4a"))
    assert "private article body" not in repr(events)


def test_output_rejects_user_symlinks_before_creating_directories(tmp_path: Path) -> None:
    target = tmp_path / "elsewhere"
    target.mkdir()
    alias = tmp_path / "alias"
    alias.symlink_to(target, target_is_directory=True)
    with pytest.raises(ArticleVoiceError, match="invalid_output"):
        synthesize("text", "kokoro-af-heart", alias / "new" / "story.m4a")
    assert not (target / "new").exists()


def test_text_input_rejects_symlink_and_large_file(tmp_path: Path) -> None:
    text = tmp_path / "article.txt"
    text.write_text("article", encoding="utf-8")
    assert _read_text(text) == "article"

    alias = tmp_path / "alias.txt"
    alias.symlink_to(text)
    with pytest.raises(ArticleVoiceError, match="invalid_article_text"):
        _read_text(alias)


def test_cli_reports_errors_without_disclosing_article_text_or_paths(tmp_path: Path) -> None:
    page = tmp_path / "private-story"
    argv = [
        "synthesize", "--text-file", str(page), "--output", str(tmp_path / "voice.m4a"),
        "--voice-id", "kokoro-af-heart",
    ]
    for contents, cause in [(None, "FileNotFoundError"), (b"\xff", "UnicodeDecodeError")]:
        if contents is not None:
            page.write_bytes(contents)
        result = subprocess.run([sys.executable, "-m", "wilted.article_voice", *argv],
                                capture_output=True, text=True, timeout=10, check=False)
        assert result.returncode == 3
        expected = {"event": "error", "code": "invalid_article_text", "detail": cause}
        assert json.loads(result.stdout) == expected
        assert str(tmp_path) not in result.stdout
        assert not result.stderr

    page.write_text("Secret article body", encoding="utf-8")
    unsupported = subprocess.run(
        [
            sys.executable, "-m", "wilted.article_voice", "synthesize",
            "--text-file", str(page), "--output", str(tmp_path / "voice.m4a"),
            "--voice-id", "casey-kasem",
        ],
        capture_output=True, text=True, timeout=10, check=False,
    )
    assert unsupported.returncode == 3
    assert unsupported.stdout.strip() == '{"event":"error","code":"unsupported_voice"}'
    assert "Secret article body" not in unsupported.stdout
    assert not unsupported.stderr

    ready = subprocess.run(
        [sys.executable, "-m", "wilted.article_voice", "availability", "--voice-id", "kokoro-af-heart"],
        capture_output=True, text=True, timeout=10, check=False,
    )
    assert ready.returncode == 0
    assert ready.stdout.strip() == '{"event":"availability","ready":true}'


def test_synthesis_rejects_oversized_article_before_daemon_call(tmp_path: Path) -> None:
    calls = 0

    def fake_pcm_stream(_text: str, _voice: str, _lang_code: str):
        nonlocal calls
        calls += 1
        yield _pcm_silence()

    with pytest.raises(ArticleVoiceError, match="invalid_article_text"):
        synthesize(
            "x" * (2 * 1024 * 1024 + 1),
            "kokoro-af-heart",
            tmp_path / "story.m4a",
            pcm_stream=fake_pcm_stream,
        )
    assert calls == 0


def test_invalid_pcm_reaps_an_encoder_that_ignores_terminate(tmp_path, monkeypatch) -> None:
    from unittest.mock import Mock

    encoder = Mock()
    encoder.poll.return_value = None
    encoder.stdin.closed = False

    def wait_after_kill():
        encoder.kill.assert_called_once_with()
        return -9

    encoder.wait.side_effect = wait_after_kill
    monkeypatch.setattr(shutil, "which", lambda _: "ffmpeg")
    monkeypatch.setattr(subprocess, "Popen", lambda *args, **kwargs: encoder)
    with pytest.raises(ArticleVoiceError, match="invalid_audio"):
        _write_m4a_stream(tmp_path / "invalid.m4a", [b""], lambda *_: None)
    encoder.wait.assert_called_once_with()
    encoder.stdin.close.assert_called_once_with()


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="ffmpeg is required by the local article media path")
def test_encoder_streams_pcm_blobs_to_bounded_m4a(tmp_path: Path) -> None:
    output = tmp_path / "story.m4a"
    events: list[tuple[str, float | None]] = []

    sample_rate, duration_ms = _write_m4a_stream(
        output,
        [_pcm_silence(2_400)],
        lambda stage, fraction: events.append((stage, fraction)),
    )

    content = output.read_bytes()
    assert content[4:8] == b"ftyp"
    assert sample_rate == 24_000
    assert 80 <= duration_ms <= 120
    assert output.stat().st_size < 100_000
    assert events == [("synthesizing", None)]

    for bad_chunk in [b"", b"\x00\x00", struct.pack("<f", float("nan"))]:
        with pytest.raises(ArticleVoiceError, match="invalid_audio"):
            _write_m4a_stream(tmp_path / "bad.m4a", [bad_chunk], lambda *_: None)


@pytest.mark.skipif(shutil.which("ffmpeg") is None, reason="ffmpeg is required by the local article media path")
def test_short_narration_uses_podcast_loudness_target_and_peak_ceiling(monkeypatch, tmp_path: Path) -> None:
    worker_directory = Path(__file__).parents[2] / "Workers"
    monkeypatch.syspath_prepend(str(worker_directory))
    from wilted_worker import cue_timing, loudness

    output = tmp_path / "private" / "story.m4a"

    def quiet_audio(path: Path, chunks, _progress) -> tuple[int, int]:
        next(iter(chunks))
        subprocess.run(
            ["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=8",
             "-af", "volume=-35dB", "-ar", "24000", "-c:a", "aac", "-b:a", "96k",
             "-movflags", "+faststart", str(path)],
            check=True, timeout=30,
        )
        return 24_000, 8_000

    synthesize(
        "Short bulletin",
        "kokoro-af-heart",
        output,
        pcm_stream=lambda _text, _voice, _lang: [_pcm_silence()],
        audio_writer=quiet_audio,
        normalize_loudness=True,
    )

    integrated, true_peak = loudness.measure(output)
    assert abs(integrated - loudness.TARGET_I) <= 1.0
    assert true_peak <= loudness.TARGET_TP + 0.1
    assert abs(cue_timing.probe_duration(output) - 8.0) <= 0.05
    assert loudness._probe_sample_rate(output) == 24_000
    assert stat.S_IMODE(output.stat().st_mode) == 0o600


def test_requested_loudness_failure_does_not_publish_audio(tmp_path: Path) -> None:
    output = tmp_path / "story.m4a"
    output.write_bytes(b"previous complete audio")

    def write(path: Path, chunks, _progress) -> tuple[int, int]:
        next(iter(chunks))
        path.write_bytes(b"M4A!" + b"\x00" * 80)
        return 24_000, 1_000

    with pytest.raises(ArticleVoiceError, match="loudness_normalization_failed") as failure:
        synthesize(
            "Short bulletin",
            "kokoro-af-heart",
            output,
            pcm_stream=lambda _text, _voice, _lang: [_pcm_silence()],
            audio_writer=write,
            normalize_loudness=True,
            loudness_normalizer=lambda *_: (None, "loudness-measure-failed"),
        )

    assert output.read_bytes() == b"previous complete audio"
    assert failure.value.detail == "loudness-measure-failed"


def test_cli_error_names_the_cause_without_message_text(monkeypatch, tmp_path: Path, capsys) -> None:
    page = tmp_path / "story.txt"
    page.write_text("Secret article body", encoding="utf-8")
    argv = ["synthesize", "--voice-id", "kokoro-af-heart", "--text-file", str(page),
            "--output", str(tmp_path / "voice.m4a")]

    def daemon_failure(*_args, **_kwargs):
        raise ArticleVoiceError("synthesis_failed") from RuntimeError(f"Secret article body at {tmp_path}")

    monkeypatch.setattr(article_voice, "synthesize", daemon_failure)
    assert article_voice.main(argv) == 3
    assert capsys.readouterr().out.strip() == '{"event":"error","code":"synthesis_failed","detail":"RuntimeError"}'

    def unplanned(*_args, **_kwargs):
        raise KeyError(f"Secret article body at {tmp_path}")

    monkeypatch.setattr(article_voice, "synthesize", unplanned)
    assert article_voice.main(argv) == 3
    assert capsys.readouterr().out.strip() == '{"event":"error","code":"unexpected","detail":"KeyError"}'


def test_loudness_reason_is_reduced_to_a_bounded_identifier() -> None:
    error = ArticleVoiceError("loudness_normalization_failed", detail="bad reason: /Users/x/a b" + "z" * 200)
    detail = article_voice._failure_detail(error)
    assert detail is not None and len(detail) <= 64
    assert "/" not in detail and " " not in detail and ":" not in detail
    assert article_voice._failure_detail(ArticleVoiceError("invalid_audio")) is None


_EXPECTED_VOICES = {
    "kokoro-af-heart": ("af_heart", "a"),
    "kokoro-af-bella": ("af_bella", "a"),
    "kokoro-af-nicole": ("af_nicole", "a"),
    "kokoro-af-aoede": ("af_aoede", "a"),
    "kokoro-af-kore": ("af_kore", "a"),
    "kokoro-af-sarah": ("af_sarah", "a"),
    "kokoro-am-michael": ("am_michael", "a"),
    "kokoro-am-fenrir": ("am_fenrir", "a"),
    "kokoro-am-puck": ("am_puck", "a"),
    "kokoro-bf-emma": ("bf_emma", "b"),
    "kokoro-bf-isabella": ("bf_isabella", "b"),
    "kokoro-bm-george": ("bm_george", "b"),
    "kokoro-bm-fable": ("bm_fable", "b"),
}


def test_allowlist_matches_the_approved_thirteen_voices() -> None:
    assert article_voice._APPROVED_VOICES == _EXPECTED_VOICES
    for wilted_id, (daemon_voice, _lang) in _EXPECTED_VOICES.items():
        assert wilted_id == "kokoro-" + daemon_voice.replace("_", "-")


@pytest.mark.parametrize(("voice_id", "expected"), sorted(_EXPECTED_VOICES.items()))
def test_every_allowlisted_voice_is_accepted_and_reaches_the_daemon_stream(
    voice_id: str, expected: tuple[str, str], monkeypatch, tmp_path: Path
) -> None:
    assert voice_availability(voice_id)
    seen: list[tuple[str, str]] = []

    def fake_pcm_stream(_text: str, voice: str, lang_code: str):
        seen.append((voice, lang_code))
        yield _pcm_silence()

    def fake_writer(path: Path, chunks, _progress) -> tuple[int, int]:
        list(chunks)
        path.write_bytes(b"\x00" * 64)
        return 24_000, 100

    synthesize("Article text.", voice_id, tmp_path / "story.m4a", pcm_stream=fake_pcm_stream, audio_writer=fake_writer)
    assert seen == [expected]


def test_british_voice_passes_british_lang_code_to_the_daemon_client(monkeypatch, tmp_path: Path) -> None:
    calls: list[tuple[str, str, str]] = []

    class FakeDaemonUnavailable(Exception):
        pass

    fake_client = ModuleType("speech_stack.client")
    fake_client.DaemonUnavailable = FakeDaemonUnavailable

    def recording_stream(text: str, *, voice: str, lang_code: str):
        calls.append((text, voice, lang_code))
        yield _pcm_silence()

    fake_client.tts_stream = recording_stream
    fake_package = ModuleType("speech_stack")
    fake_package.client = fake_client
    monkeypatch.setitem(sys.modules, "speech_stack", fake_package)
    monkeypatch.setitem(sys.modules, "speech_stack.client", fake_client)

    def fake_writer(path: Path, chunks, _progress) -> tuple[int, int]:
        list(chunks)
        path.write_bytes(b"\x00" * 64)
        return 24_000, 100

    synthesize("Article text.", "kokoro-bf-emma", tmp_path / "story.m4a", audio_writer=fake_writer)
    assert calls == [("Article text.", "bf_emma", "b")]


def _swift_voice_ids(relative: str, enum_name: str) -> list[str]:
    root = Path(__file__).resolve().parents[3]
    source = (root / relative).read_text(encoding="utf-8")
    start = source.index(f"enum {enum_name}")
    body = source[start : source.index("\n}", start)]
    return re.findall(r'case \w+ = "(kokoro-[a-z-]+)"', body)


def test_swift_enums_and_python_allowlist_never_drift() -> None:
    python_ids = list(article_voice._APPROVED_VOICES)
    mac = _swift_voice_ids(
        "Producer/Sources/WiltedProducer/ArticleNarrationCoordinator.swift", "ApprovedReadingVoiceID"
    )
    phone = _swift_voice_ids("WiltediOS/Library/LibraryAppModel+BulletinAudio.swift", "LibraryApprovedBulletinVoiceID")
    assert len(python_ids) == 13
    assert mac == python_ids
    assert phone == python_ids
