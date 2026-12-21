"""Tests for `ad_feedback_match`: feedback is tied to its exact original, offline."""
from __future__ import annotations

import hashlib
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

import ad_feedback_match as match
import ad_feedback_weekly as weekly

ITEM, REV = "item-1", "rev-1"
AUDIO = b"original-audio-bytes"
HASH = "sha256:" + hashlib.sha256(AUDIO).hexdigest()
# kept: [0,100) -> output 0; [130,230) -> output 100 (an ad cut at 100..130)
KEPT = [
    {"originalStartSeconds": 0.0, "originalEndSeconds": 100.0, "outputStartSeconds": 0.0},
    {"originalStartSeconds": 130.0, "originalEndSeconds": 230.0, "outputStartSeconds": 100.0},
]


def status(revision=REV, *, outcome="succeeded", kept=KEPT, source_hash=HASH):
    payload = {"terminalResult": {"outcome": outcome, "revisionID": revision}}
    if kept is not None:
        payload["timeline"] = {"kept": kept, "removed": []}
    if source_hash is not None:
        payload["evidence"] = {"kind": "podcast-pipeline-provenance",
                               "fields": {"sourceHash": source_hash}}
    return payload


def entry(entry_id="fb-1", played=150.0, original=180.0, **overrides):
    base = {"id": entry_id, "kind": "adHere", "itemID": ITEM, "revisionID": REV,
            "playedSeconds": played, "originalSeconds": original, "mapping": "mapped",
            "nearestCut": None, "engineVersion": "e", "pipelineFingerprint": "f",
            "createdAt": "2026-11-23T12:00:00Z", "deviceID": "d", "source": "mac",
            "showTitle": "S", "episodeTitle": "E", "review": "accepted", "label": None,
            "reviewedAt": None}
    base.update(overrides)
    return base


class MatchTestCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.library = self.root / "library.sqlite"
        self.originals = self.root / "originals"
        self.store = self.root / "store"
        self.cache = self.root / "cache"

    def write_library(self, rows):
        connection = sqlite3.connect(self.library)
        try:
            connection.execute("CREATE TABLE ZPREPARATIONRECORD"
                               " (ZITEMID TEXT, ZEMITTEDAT REAL, ZSTATUSDATA BLOB)")
            connection.executemany(
                "INSERT INTO ZPREPARATIONRECORD VALUES (?, ?, ?)",
                [(ITEM, emitted, json.dumps(payload)) for emitted, payload in rows])
            connection.commit()
        finally:
            connection.close()

    def write_original(self, data=AUDIO):
        self.originals.mkdir(exist_ok=True)
        (self.originals / f"{ITEM}.mp3").write_bytes(data)

    def write_segments(self, segments, directory=None):
        directory = directory or self.cache
        directory.mkdir(exist_ok=True)
        (directory / "one.json").write_text(
            json.dumps({"sourceHash": HASH, "segments": segments}), encoding="utf-8")

    def sources(self, **overrides):
        values = dict(library=self.library, cache=self.cache, store=self.store,
                      originals=self.originals)
        values.update(overrides)
        return match.MatchSources(**values)

    def run_match(self, row=None, **overrides):
        return match.match_entry(row or entry(), self.sources(**overrides))


class MatchEntryTests(MatchTestCase):
    def test_exact_match_with_local_original(self):
        self.write_library([(1.0, status())])
        self.write_original()
        result = self.run_match()
        self.assertEqual(result["matchStatus"], "matched")
        self.assertEqual(result["originalSecondsRecomputed"], 180.0)
        self.assertEqual(result["matchEvidence"]["localOriginal"], "hash-matches")
        self.assertEqual(result["matchEvidence"]["sourceHash"], HASH)

    def test_journal_only_is_resolved(self):
        self.write_library([(1.0, status())])
        result = self.run_match()
        self.assertEqual(result["matchStatus"], "resolved")
        self.assertEqual(result["matchEvidence"]["localOriginal"], "absent")

    def test_changed_bytes_are_unresolved(self):
        self.write_library([(1.0, status())])
        self.write_original(b"someone re-encoded this")
        result = self.run_match()
        self.assertEqual(result["matchStatus"], "unresolved")
        self.assertEqual(result["matchEvidence"]["reason"], "local-original-bytes-changed")

    def test_wrong_revision_is_unresolved(self):
        self.write_library([(1.0, status("rev-other"))])
        result = self.run_match()
        self.assertEqual(result["matchStatus"], "unresolved")
        self.assertEqual(result["matchEvidence"]["reason"], "no-successful-record-for-revision")

    def test_failed_only_record_is_unresolved(self):
        self.write_library([(1.0, status(outcome="failed"))])
        self.assertEqual(self.run_match()["matchStatus"], "unresolved")

    def test_newest_successful_record_wins_over_failed_and_older(self):
        older = status(source_hash="sha256:" + "0" * 64)
        self.write_library([(1.0, older), (2.0, status()), (3.0, status(outcome="failed"))])
        result = self.run_match()
        self.assertEqual(result["matchEvidence"]["sourceHash"], HASH)

    def test_missing_source_hash_is_unresolved(self):
        self.write_library([(1.0, status(source_hash=None))])
        result = self.run_match()
        self.assertEqual(result["matchEvidence"]["reason"], "journal-lacks-sourceHash")

    def test_playhead_on_seam_maps_to_start_after_cut(self):
        self.write_library([(1.0, status())])
        result = self.run_match(entry(played=100.0, original=130.0))
        self.assertEqual(result["matchStatus"], "resolved")
        self.assertEqual(result["originalSecondsRecomputed"], 130.0)

    def test_playhead_past_end_is_clamped_unresolved(self):
        self.write_library([(1.0, status())])
        result = self.run_match(entry(played=500.0, original=230.0))
        self.assertEqual(result["matchStatus"], "unresolved")
        self.assertEqual(result["matchEvidence"]["timing"], "clamped")
        self.assertEqual(result["originalSecondsRecomputed"], 230.0)

    def test_recorded_original_disagreement_is_unresolved(self):
        self.write_library([(1.0, status())])
        result = self.run_match(entry(original=170.0))
        self.assertEqual(result["matchEvidence"]["reason"], "recorded-original-disagrees")
        self.assertEqual(result["matchStatus"], "unresolved")

    def test_missing_timeline_is_unresolved(self):
        self.write_library([(1.0, status(kept=None))])
        result = self.run_match()
        self.assertEqual(result["matchStatus"], "unresolved")
        self.assertIsNone(result["originalSecondsRecomputed"])

    def test_missing_library_is_unresolved(self):
        result = self.run_match()
        self.assertEqual(result["matchEvidence"]["reason"], "library-missing")
        self.assertEqual(match.match_entry(entry(), match.MatchSources())["matchStatus"], "unresolved")

    def test_speech_segment_present(self):
        self.write_library([(1.0, status())])
        self.write_segments([{"start_s": 170.0, "end_s": 190.0, "text": "brought to you by"}])
        speech = self.run_match()["matchEvidence"]["speech"]
        self.assertEqual(speech["status"], "aligned")
        self.assertEqual(speech["text"], "brought to you by")

    def test_speech_segment_absent_without_transcript(self):
        self.write_library([(1.0, status())])
        self.assertEqual(self.run_match()["matchEvidence"]["speech"], {"status": "absent"})

    def test_speech_segment_prefers_pinned_store_and_flags_disagreement(self):
        self.write_library([(1.0, status())])
        self.write_segments([{"start_s": 0.0, "end_s": 20.0, "text": "short transcript"}], self.store)
        speech = self.run_match()["matchEvidence"]["speech"]
        self.assertEqual(speech["status"], "disagrees")
        self.assertEqual(speech["transcriptEndSeconds"], 20.0)

    def test_speech_never_changes_match_status(self):
        self.write_library([(1.0, status())])
        self.write_segments([{"start_s": 0.0, "end_s": 20.0, "text": "x"}])
        self.assertEqual(self.run_match()["matchStatus"], "resolved")

    def test_rerun_is_idempotent_and_leaves_inputs_alone(self):
        self.write_library([(1.0, status())])
        self.write_original()
        before = self.library.read_bytes()
        first, second = self.run_match(), self.run_match()
        self.assertEqual(first, second)
        self.assertEqual(self.library.read_bytes(), before)


class WeeklyReplayTests(MatchTestCase):
    def run_week(self, rows):
        feedback = self.root / "inbox.json"
        feedback.write_text(json.dumps({"version": 1, "entries": rows}), encoding="utf-8")
        return weekly.run_weekly(
            feedback=feedback, runs_root=self.root / "runs", history_root=self.root / "history",
            week_start="2026-11-23", prior_ledgers=[], match_sources=self.sources())

    def ledger(self, result):
        return json.loads((result["runDirectory"] / "ledger.json").read_text(encoding="utf-8"))

    def test_replay_writes_status_per_case_and_refreshes_annotated_rows(self):
        self.write_library([(1.0, status())])
        self.write_original()
        rows = [entry("a"), entry("b", played=500.0, original=230.0)]
        result = self.run_week(rows)[0]
        by_id = {row["id"]: row for row in self.ledger(result)["entries"]}
        self.assertEqual(by_id["a"]["matchStatus"], "matched")
        self.assertEqual(by_id["b"]["matchStatus"], "unresolved")
        self.assertEqual(by_id["a"]["originalSecondsRecomputed"], 180.0)
        self.assertEqual(by_id["a"]["identity"]["originalSeconds"], 180.0)

        # Annotate row a with stale generated values; the originals vanish before the rerun.
        ledger_path = result["runDirectory"] / "ledger.json"
        ledger = self.ledger(result)
        identity_before = by_id["a"]["identity"]
        for row in ledger["entries"]:
            if row["id"] == "a":
                row.update(disposition="reproduced", findings="human note", matchStatus="matched",
                           matchEvidence={"stale": True}, originalSecondsRecomputed=1.0)
        ledger_path.write_text(json.dumps(ledger), encoding="utf-8")
        ledger_path.chmod(0o600)
        (self.originals / f"{ITEM}.mp3").unlink()

        again = self.ledger(self.run_week(rows)[0])
        row = next(item for item in again["entries"] if item["id"] == "a")
        self.assertEqual(row["findings"], "human note")
        self.assertEqual(row["matchStatus"], "resolved")
        self.assertNotIn("stale", row["matchEvidence"])
        self.assertEqual(row["originalSecondsRecomputed"], 180.0)
        self.assertEqual(row["identity"], identity_before)

    def test_replay_without_sources_marks_everything_unresolved(self):
        feedback = self.root / "inbox.json"
        feedback.write_text(json.dumps({"version": 1, "entries": [entry()]}), encoding="utf-8")
        result = weekly.run_weekly(
            feedback=feedback, runs_root=self.root / "runs", history_root=self.root / "history",
            week_start="2026-11-23", prior_ledgers=[])[0]
        self.assertEqual(self.ledger(result)["entries"][0]["matchStatus"], "unresolved")


if __name__ == "__main__":
    unittest.main()
