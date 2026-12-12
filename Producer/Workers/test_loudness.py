"""Tests for opt-in loudness normalization against real ffmpeg measurements."""
from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from hashlib import sha256
from pathlib import Path
from unittest import mock

from wilted_worker import cue_timing, loudness
from wilted_worker import loudness as _worker_loudness
from worker_test_support import FakeSegment, install_fake_wilted, wp

_SYNTHETIC_MEASUREMENT = "import sys; sys.stderr.write(sys.argv[1]); sys.stderr.flush()"


def synthetic_measurement_command(measurement: dict) -> list[str]:
    """A short-lived child that stands in for one ffmpeg measurement pass."""
    return [sys.executable, "-c", _SYNTHETIC_MEASUREMENT, json.dumps(measurement)]


class LoudnessProgressTests(unittest.TestCase):
    def test_podcast_passes_report_distinct_stages_with_and_without_correction(self):
        for encoded_lufs, corrected in ((-16.0, False), (-18.0, True)):
            with self.subTest(corrected=corrected), tempfile.TemporaryDirectory() as scratch:
                root = Path(scratch)
                source, output = root / "source.mp3", root / "prepared.mp3"
                source.write_bytes(b"source")
                measures = iter([encoded_lufs, -16.0])
                passes = []
                measurement_commands = []
                real_measurement_command = loudness._measurement_command

                def built_measurement_command(path, *, filter_chain=None):
                    command = real_measurement_command(path, filter_chain=filter_chain)
                    if path != source:
                        return command
                    measurement_commands.append((filter_chain, command))
                    if filter_chain is None:
                        return synthetic_measurement_command({"input_i": -24.0, "input_tp": -10.0})
                    # Only the filtered input gives +1.5 dB. Exercise both
                    # the integrated target and the peak ceiling as the limit.
                    values = (-17.5, -6.0) if corrected else (-20.0, -3.0)
                    return synthetic_measurement_command({"input_i": values[0], "input_tp": values[1]})

                def ffmpeg(command, *, timeout_s, stage):
                    passes.append((stage, command[command.index("-af") + 1]))
                    if command[-1] == "-":
                        return '{"input_i": %s, "input_tp": -3.0}' % next(measures)
                    Path(command[-1]).write_bytes(b"render")
                    return ""

                with mock.patch.object(loudness, "_measurement_command", side_effect=built_measurement_command), \
                        mock.patch.object(loudness, "RENDER_PROGRESS_INTERVAL_S", 3600.0), \
                        mock.patch.object(cue_timing, "_run_render_with_progress", side_effect=ffmpeg), \
                        mock.patch.object(cue_timing, "probe_duration", return_value=15.0), \
                        mock.patch.object(loudness.reporting, "progress") as report:
                    metrics, skipped = loudness.normalize(source, output)

                self.assertIsNone(skipped)
                self.assertEqual(metrics["inputIntegratedLufs"], -24.0)
                self.assertEqual(metrics["inputTruePeakDbtp"], -10.0)
                self.assertEqual(metrics["outputIntegratedLufs"], -16.0)
                self.assertEqual(source.read_bytes(), b"source")
                self.assertEqual(output.read_bytes(), b"render")
                report.assert_called_once_with("audio.loudness.render", "normalizing to -16 LUFS")
                analysis = "loudnorm=I=-16.0:TP=-1.5:LRA=11:print_format=json"
                # The paired input measurements build exactly the commands the
                # serial passes used to, in the same order and with the same
                # roles: the unfiltered pass feeds the before metrics and the
                # filtered pass sets the gain below.
                self.assertEqual(measurement_commands, [
                    (None, ["ffmpeg", "-hide_banner", "-nostats", "-v", "info", "-i", str(source),
                            "-map", "0:a:0", "-af", analysis, "-f", "null", "-"]),
                    (loudness.VOICE_LEVEL_FILTER,
                     ["ffmpeg", "-hide_banner", "-nostats", "-v", "info", "-i", str(source),
                      "-map", "0:a:0", "-af", f"{loudness.VOICE_LEVEL_FILTER},{analysis}", "-f", "null", "-"]),
                ])
                expected = [
                    ("audio.loudness.render.progress", f"{loudness.VOICE_LEVEL_FILTER},volume=1.500000dB"),
                    ("audio.loudness.verify.progress", analysis),
                ]
                if corrected:
                    expected += [
                        ("audio.loudness.correct.progress", "volume=1.500000dB"),
                        ("audio.loudness.verify.final.progress", analysis),
                    ]
                self.assertEqual(passes, expected)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "ffmpeg is not installed")
class LoudnessTests(unittest.TestCase):
    def test_quiet_and_loud_inputs_reach_the_same_integrated_target(self):
        with tempfile.TemporaryDirectory(prefix="wilted-loudness-") as scratch:
            root = Path(scratch)
            results = []
            for name, gain in (("quiet", "-35dB"), ("loud", "-14dB")):
                source = root / f"{name}.mp3"
                output = root / f"{name}-levelled.mp3"
                subprocess.run(
                    ["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i",
                     "sine=frequency=440:duration=10", "-af", f"volume={gain}",
                     "-c:a", "libmp3lame", "-q:a", "3", str(source)],
                    check=True, timeout=30,
                )
                before_duration = cue_timing.probe_duration(source)
                metrics, skipped = loudness.normalize(source, output)
                self.assertIsNone(skipped)
                self.assertIsNotNone(metrics)
                measured_i, measured_tp = loudness.measure(output)
                after_duration = cue_timing.probe_duration(output)
                self.assertLessEqual(abs(measured_i - loudness.TARGET_I), 1.0)
                self.assertLessEqual(measured_tp, loudness.TARGET_TP + 0.1)
                self.assertLessEqual(abs(before_duration - after_duration), 0.05)
                self.assertEqual(metrics["outputIntegratedLufs"], round(measured_i, 2))
                results.append(measured_i)
            self.assertLessEqual(abs(results[0] - results[1]), 1.0)

    def test_short_quiet_peaky_speech_meets_targets_after_lossy_encode(self):
        # Quiet synthesized speech (about -29 LUFS) with peaks far above its loudness:
        # the former single-pass loudnorm left the AAC encode above the true-peak
        # ceiling and short of the integrated target, so it was rejected.
        tone = ("aevalsrc=0.04*sin(2*PI*180*t)*(0.5+0.5*sin(2*PI*3*t))"
                "+0.35*sin(2*PI*1200*t)*lt(mod(t\\,0.4)\\,0.006):s=24000:d={duration}")
        # Dense broadband syllables with a voiced buzz (about -36 LUFS): at the default AAC
        # bitrate the encode lifted true peak past the -1.4 dBTP check, the failure
        # seen on the bm_fable Kokoro voice.
        noise = ("anoisesrc=c=pink:a=0.1:r=24000:d={duration}:seed=1,"
                 "volume=0.5+0.5*sin(2*PI*3*t):eval=frame,"
                 "aeval=val(0)+0.08*lt(mod(100*t\\,1)\\,0.05)*abs(sin(2*PI*2*t))")
        with tempfile.TemporaryDirectory(prefix="wilted-short-loudness-") as scratch:
            root = Path(scratch)
            for name, signal, duration in (("tone", tone, 2), ("tone", tone, 5), ("noise", noise, 10)):
                source = root / f"{name}-{duration}.m4a"
                output = root / f"{name}-{duration}-levelled.m4a"
                subprocess.run(
                    ["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", signal.format(duration=duration),
                     "-c:a", "aac", str(source)],
                    check=True, timeout=30,
                )
                metrics, skipped = loudness.normalize_short(source, output)
                self.assertIsNone(skipped, f"{duration}s {name} clip was rejected")
                measured_i, measured_tp = loudness.measure(output)
                self.assertLessEqual(abs(measured_i - loudness.TARGET_I), 1.0)
                self.assertLessEqual(measured_tp, loudness.TARGET_TP + 0.1)
                self.assertEqual(metrics["outputIntegratedLufs"], round(measured_i, 2))
                self.assertLessEqual(abs(cue_timing.probe_duration(source) - cue_timing.probe_duration(output)), 0.05)
                self.assertEqual(loudness._probe_sample_rate(output), 24000)

    def test_short_retries_use_observed_slope_and_lower_ceiling_after_peak_overshoot(self):
        # Scripted measurements drive every retry path: a first-step correction, a
        # slope from two renders, a peak overshoot that lowers the limiter ceiling,
        # and a fourth render; a clip that never converges is still rejected.
        def run(measurements):
            commands = []

            def render(command, **_kwargs):
                commands.append(command)
                Path(command[-1]).write_bytes(b"audio")

            with tempfile.TemporaryDirectory(prefix="wilted-short-retry-") as scratch:
                source, output = Path(scratch) / "speech.m4a", Path(scratch) / "levelled.m4a"
                source.write_bytes(b"audio")
                with mock.patch.object(loudness, "measure", side_effect=measurements), \
                        mock.patch.object(loudness._cue, "_run_render_with_progress", side_effect=render), \
                        mock.patch.object(loudness._cue, "probe_duration", return_value=5.0), \
                        mock.patch.object(loudness, "_probe_sample_rate", return_value=24000):
                    result = loudness.normalize_short(source, output)
                    produced = output.exists()
            filters = [command[command.index("-af") + 1] for command in commands]
            gains = [float(f.split("volume=")[1].split("dB")[0]) for f in filters]
            limits = [float(f.split("alimiter=limit=")[1].split(":")[0]) for f in filters]
            self.assertTrue(all(command[command.index("-b:a") + 1] == "128k" for command in commands))
            return result, produced, gains, limits

        (metrics, reason), produced, gains, limits = run(
            [(-26.0, -8.0), (-17.0, -1.9), (-16.6, -1.9), (-16.1, -1.0), (-16.2, -1.8)])
        self.assertIsNone(reason)
        self.assertTrue(produced)
        self.assertEqual((metrics["outputIntegratedLufs"], metrics["outputTruePeakDbtp"]), (-16.2, -1.8))
        for actual, expected in zip(gains, (10.0, 10.0 + 1.0 / 0.6, 10.0 + 1.0 / 0.6 + 0.6 / 0.24, 10.0 + 1.0 / 0.6 + 0.6 / 0.24)):
            self.assertAlmostEqual(actual, expected, places=4)
        self.assertEqual(len(gains), 4)
        for actual, expected in zip(limits, (-2.0, -2.0, -2.0, -2.6)):
            self.assertAlmostEqual(actual, 10 ** (expected / 20), places=5)

        (metrics, reason), produced, gains, _ = run([(-26.0, -8.0)] + [(-17.5, -1.9)] * 4)
        self.assertIsNone(metrics)
        self.assertEqual(reason, "loudness-target-unreachable")
        self.assertFalse(produced)
        self.assertEqual(len(gains), 4)

    def test_voice_level_filter_reduces_a_quiet_guest_loud_host_difference(self):
        half = 5  # seconds per level; the gap and the reduction below are the same at 10
        with tempfile.TemporaryDirectory(prefix="wilted-two-level-") as scratch:
            root = Path(scratch)
            source, output = root / "two-level.mp3", root / "two-level-normalized.mp3"
            subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", f"sine=frequency=440:duration={half}",
                 "-f", "lavfi", "-i", f"sine=frequency=660:duration={half}", "-filter_complex",
                 "[0:a]volume=-35dB[quiet];[1:a]volume=-14dB[loud];[quiet][loud]concat=n=2:v=0:a=1[out]",
                 "-map", "[out]", "-c:a", "libmp3lame", "-q:a", "3", str(source)],
                check=True, timeout=30,
            )

            def level_of_half(path: Path, index: int) -> float:
                # One loudness measurement of one half, through a trim in the
                # filtergraph, instead of cutting and re-encoding a clip first.
                window = f"atrim=start={index * half}:end={(index + 1) * half},asetpts=PTS-STARTPTS"
                return loudness.measure(path, filter_chain=window)[0]

            before = [level_of_half(source, index) for index in (0, 1)]
            metrics, skipped = loudness.normalize(source, output)
            self.assertIsNone(skipped)
            self.assertIsNotNone(metrics)
            after = [level_of_half(output, index) for index in (0, 1)]
            self.assertGreater(abs(before[1] - before[0]), 15.0)
            self.assertGreaterEqual(abs(before[1] - before[0]) - abs(after[1] - after[0]), 6.0)
            self.assertLessEqual(abs(loudness.measure(output)[0] - loudness.TARGET_I), 1.0)

    def test_unmeasurable_or_unsupported_source_is_skipped_without_replacing_it(self):
        with tempfile.TemporaryDirectory(prefix="wilted-loudness-skip-") as scratch:
            root = Path(scratch)
            source, output = root / "silent.wav", root / "prepared.mp3"
            subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
                 "-t", "2", str(source)],
                check=True, timeout=30,
            )
            original = source.read_bytes()
            metrics, reason = loudness.normalize(source, output)
            self.assertIsNone(metrics)
            self.assertEqual(reason, "loudness-measure-failed")
            self.assertEqual(source.read_bytes(), original)
            self.assertFalse(output.exists())
            metrics, reason = loudness.normalize(source, root / "prepared.unsupported")
            self.assertIsNone(metrics)
            self.assertEqual(reason, "cut-container-unsupported")
            self.assertEqual(source.read_bytes(), original)

    def test_opted_in_silent_episode_stays_playable_and_reports_skipped_leveling(self):
        with tempfile.TemporaryDirectory(prefix="wilted-silent-worker-") as scratch:
            root = Path(scratch)
            source, output = root / "silent.wav", root / "prepared.mp3"
            subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono",
                 "-t", "2", str(source)],
                check=True, timeout=30,
            )
            original = source.read_bytes()
            install_fake_wilted()
            result = wp.run({
                "protocolVersion": 2, "audioPath": str(source), "outputPath": str(output),
                "removeAds": False, "allowSpeechToText": False, "evenOutVoiceLoudness": True,
            })
            self.assertFalse(result["audioChanged"])
            self.assertEqual(result["audioPath"], str(source))
            self.assertEqual(result["audioLoudnessSkippedReason"], "loudness-measure-failed")
            self.assertFalse(output.exists())
            self.assertEqual(source.read_bytes(), original)

    def test_worker_opt_in_renders_full_identity_map_without_moving_transcript_cues(self):
        with tempfile.TemporaryDirectory(prefix="wilted-worker-level-") as scratch:
            root = Path(scratch)
            source, output = root / "source.mp3", root / "prepared.mp3"
            subprocess.run(
                ["ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=440:duration=6",
                 "-c:a", "libmp3lame", "-q:a", "3", str(source)],
                check=True, timeout=30,
            )
            install_fake_wilted({"vtt": [FakeSegment(1, 2, "quiet guest"), FakeSegment(3, 4, "host")]})
            body_hash = sha256(source.read_bytes()).digest()
            request = {
                "protocolVersion": 2, "audioPath": str(source), "outputPath": str(output),
                "removeAds": False, "allowSpeechToText": False,
                "publishedTranscript": {
                    "body": "WEBVTT" + chr(10) + chr(10)
                            + "00:00:01.000 --> 00:00:02.000" + chr(10) + "quiet guest" + chr(10) + chr(10)
                            + "00:00:03.000 --> 00:00:04.000" + chr(10) + "host" + chr(10),
                    "mediaType": "text/vtt", "url": "https://example.test/show.vtt",
                },
            }
            with mock.patch.object(_worker_loudness, "normalize", side_effect=AssertionError("off switch rendered")) as normalize_mock:
                unchanged = wp.run(request)
            normalize_mock.assert_not_called()
            self.assertFalse(unchanged["audioChanged"])
            self.assertEqual(unchanged["audioPath"], str(source))
            self.assertEqual(sha256(source.read_bytes()).digest(), body_hash)

            request["evenOutVoiceLoudness"] = True
            output.write_bytes(b"stale render from a cancelled preparation")
            result = wp.run(request)
            self.assertTrue(result["audioChanged"])
            self.assertEqual(result["audioPath"], str(output))
            self.assertEqual([cue["text"] for cue in result["cues"]], ["quiet guest", "host"])
            self.assertEqual([(cue["startSeconds"], cue["endSeconds"]) for cue in result["cues"]],
                             [(1.0, 2.0), (3.0, 4.0)])
            self.assertEqual(result["keepIntervals"], [
                {"startSeconds": 0.0, "endSeconds": 6.0, "outputStartSeconds": 0.0}
            ])
            self.assertLessEqual(abs(cue_timing.probe_duration(source) - cue_timing.probe_duration(output)), 0.05)


if __name__ == "__main__":
    unittest.main()
