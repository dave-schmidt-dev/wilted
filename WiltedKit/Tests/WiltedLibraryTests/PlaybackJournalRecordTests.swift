import Foundation
import WiltedDomain
import XCTest
@testable import WiltedLibrary

final class PlaybackJournalRecordTests: XCTestCase {
    func testItemTagIsStableNamespacedAndDoesNotRepeatTheRawIdentifier() throws {
        let raw = "fixture-private-episode-7d63"
        let item = try ItemID(rawValue: raw)

        let first = PlaybackJournalRecord.itemTag(item)
        let second = PlaybackJournalRecord.itemTag(try ItemID(rawValue: raw))

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("item-"))
        XCTAssertEqual(first.count, 25)
        XCTAssertNotEqual(first, raw)
        XCTAssertFalse(first.contains(raw))
        XCTAssertNotEqual(first, PlaybackJournalRecord.itemTag(try ItemID(rawValue: "fixture-private-episode-7d64")))
    }

    func testTypedRecordContainsOnlyVersionedCorrelationAndPlaybackState() throws {
        let item = try ItemID(rawValue: "fixture-private-episode")
        let line = PlaybackJournalRecord(
            source: .phone, event: .routeLost, itemID: item,
            positionSeconds: 55.4, epoch: 8, cause: .routeLoss,
            result: .paused, isPlaying: false, speechHeld: true).line

        XCTAssertTrue(line.hasPrefix("schema=2 source=phone event=route-lost"), line)
        XCTAssertTrue(line.contains("item=\(PlaybackJournalRecord.itemTag(item))"), line)
        XCTAssertTrue(line.contains("position=55.4 epoch=8 cause=route-loss result=paused playing=false speech-held=true"), line)
        XCTAssertFalse(line.contains(item.rawValue))
        let publicLine = PlaybackJournalRecord(
            source: .phone, event: .routeLost, itemID: item,
            positionSeconds: 55.4, epoch: 8, cause: .routeLoss,
            result: .paused, isPlaying: false, speechHeld: true).publicLogLine
        XCTAssertEqual(publicLine, "schema=2 source=phone event=route-lost cause=route-loss result=paused")
        XCTAssertFalse(publicLine.contains("item="))
        XCTAssertFalse(publicLine.contains("position="))
    }

    func testLegacyFreeFormLineDropsContentAndPseudonymizesItemIDs() throws {
        let raw = "fixture-private-episode"
        let item = try ItemID(rawValue: raw)
        let line = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "start entry=\(raw) title=\"Private show and episode\" position=15 autoplay=true account=owner-secret")

        XCTAssertEqual(
            line,
            "schema=2 start item=\(PlaybackJournalRecord.itemTag(item)) position=15.0 autoplay=true")
        XCTAssertFalse(line.contains(raw))
        XCTAssertFalse(line.contains("Private show"))
        XCTAssertFalse(line.contains("owner-secret"))
    }

    func testUnloadLegacyLineKeepsBoundedReasonAndTriggerAndHashesItem() throws {
        let raw = "entry-1"
        let item = try ItemID(rawValue: raw)
        let line = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "stop reason=unload trigger=explicit-stop entry=\(raw) position=51.0")

        XCTAssertEqual(
            line,
            "schema=2 stop reason=unload trigger=explicit-stop item=\(PlaybackJournalRecord.itemTag(item)) position=51.0")
        XCTAssertEqual(
            PlaybackJournalPrivacy.publicLogLine(from: line),
            "schema=2 source=phone event=stop cause=unload")
        XCTAssertFalse(line.contains(raw))
        XCTAssertFalse(PlaybackJournalPrivacy.publicLogLine(from: line).contains("item="))
    }

    func testUnknownLegacyEventAndQuotedValuesAreNotWritten() {
        let line = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "private-title question=\"Delete Show?\" reason=\"raw account details\" owner=owner-id")

        XCTAssertEqual(line, "schema=2 event-unknown")
        XCTAssertFalse(line.contains("Delete Show"))
        XCTAssertFalse(line.contains("account"))
        XCTAssertFalse(line.contains("owner-id"))
    }

    func testDecoderFinishVocabularyKeepsOwnerPrivateDurationAndScrubsPublicLog() throws {
        let raw = "fixture-decoder-item-41"
        let item = try ItemID(rawValue: raw)
        let tag = PlaybackJournalRecord.itemTag(item)

        for result in ["accepted", "premature", "failed", "stale"] {
            let line = PlaybackJournalPrivacy.sanitizeLegacyLine(
                "decoder-finish method=audioPlayerDidFinishPlaying result=\(result) entry=\(raw) position=18.4 duration=600.24 error=\"AVError -11800\" url=https://synthetic.invalid/a.m4a title=\"Synthetic Title\"")
            XCTAssertEqual(
                line,
                "schema=2 decoder-finish method=audioPlayerDidFinishPlaying result=\(result) item=\(tag) position=18.4 duration=600.2",
                "result=\(result)")
            XCTAssertFalse(line.contains(raw))
            XCTAssertFalse(line.contains("AVError"))
            XCTAssertFalse(line.contains("synthetic.invalid"))
            XCTAssertFalse(line.contains("Synthetic Title"))

            let publicLine = PlaybackJournalPrivacy.publicLogLine(from: line)
            XCTAssertEqual(publicLine, "schema=2 source=phone event=decoder-finish result=\(result)")
            XCTAssertFalse(publicLine.contains("item="))
            XCTAssertFalse(publicLine.contains("position="))
            XCTAssertFalse(publicLine.contains("duration="))
            XCTAssertFalse(publicLine.contains("method="))
        }

        let staleWithoutItem = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decoder-finish method=audioPlayerDidFinishPlaying result=stale entry=none position=0 duration=0")
        XCTAssertEqual(
            staleWithoutItem,
            "schema=2 decoder-finish method=audioPlayerDidFinishPlaying result=stale position=0.0 duration=0.0")
        XCTAssertFalse(staleWithoutItem.contains("item="))

        let invalidFields = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decoder-finish method=otherDelegateCallback result=unexpected duration=-3 position=nan")
        XCTAssertEqual(invalidFields, "schema=2 decoder-finish")
        XCTAssertEqual(
            PlaybackJournalPrivacy.publicLogLine(from: invalidFields),
            "schema=2 source=phone event=decoder-finish")
    }

    func testDecisionActionsAndMethodsAreAllowlistedAndUnknownValuesRedacted() throws {
        let raw = "fixture-decision-item"
        let tag = PlaybackJournalRecord.itemTag(try ItemID(rawValue: raw))
        let actions = ["markDone", "removeFromLarder", "restore", "reorder", "decideNewEpisode"]
        let methods = [
            "markPlayedOut", "voiceTarget", "episodeRow", "swipeConfirmation",
            "playerControls", "episodeDetail", "restoreCompletion", "chooseNewEpisode", "unknown"
        ]

        for action in actions {
            for method in methods {
                let begun = PlaybackJournalPrivacy.sanitizeLegacyLine(
                    "decision-begun action=\(action) entry=\(raw) method=\(method) silent=\(method == "markPlayedOut") title=\"Hidden\"")
                XCTAssertEqual(
                    begun,
                    "schema=2 decision-begun action=\(action) item=\(tag) method=\(method) silent=\(method == "markPlayedOut")")
                XCTAssertEqual(
                    PlaybackJournalPrivacy.publicLogLine(from: begun),
                    "schema=2 source=phone event=decision-begun")
            }
            let sent = PlaybackJournalPrivacy.sanitizeLegacyLine(
                "decision-sent action=\(action) entry=\(raw) method=episodeRow")
            XCTAssertEqual(sent, "schema=2 decision-sent action=\(action) item=\(tag) method=episodeRow")

            let forgotten = PlaybackJournalPrivacy.sanitizeLegacyLine(
                "decision-forgotten action=\(action) entry=\(raw) method=episodeRow why=library-shows-it")
            XCTAssertEqual(
                forgotten,
                "schema=2 decision-forgotten action=\(action) item=\(tag) method=episodeRow why=library-shows-it")
        }

        let redacted = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decision-begun action=customDelete entry=\(raw) method=headsetButton choice=customChoice silent=false reason=\"secret\"")
        XCTAssertEqual(redacted, "schema=2 decision-begun item=\(tag) silent=false")
        let failedSave = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "decision-save-failed action=decideNewEpisode entry=\(raw) method=chooseNewEpisode choice=skip")
        XCTAssertEqual(failedSave, "schema=2 decision-save-failed action=decideNewEpisode item=\(tag) method=chooseNewEpisode choice=skip")
        XCTAssertEqual(PlaybackJournalPrivacy.publicLogLine(from: failedSave), "schema=2 source=phone event=decision-save-failed")
    }

    func testRemoteCommandAllowlistKeepsProductionLogNamesAndDropsInferredOrPrivateValues() throws {
        let raw = "fixture-remote-item"
        let tag = PlaybackJournalRecord.itemTag(try ItemID(rawValue: raw))
        let commands = [
            "play", "pause", "togglePlayPause", "skipForward", "skipBackward",
            "seek", "setRate", "beginSeeking", "endSeeking"
        ]
        for command in commands {
            let line = PlaybackJournalPrivacy.sanitizeLegacyLine(
                "remote-command command=\(command) loaded=true result=handled entry=\(raw) position=42.5")
            XCTAssertEqual(
                line,
                "schema=2 remote-command command=\(command) loaded=true result=handled item=\(tag) position=42.5")
            XCTAssertEqual(
                PlaybackJournalPrivacy.publicLogLine(from: line),
                "schema=2 source=phone event=remote-command result=handled")
        }

        let unknownCommand = PlaybackJournalPrivacy.sanitizeLegacyLine(
            "remote-command command=carSteeringWheel loaded=true result=handled device=\"Private Car\" rate=1.5")
        XCTAssertEqual(unknownCommand, "schema=2 remote-command loaded=true result=handled")
        XCTAssertFalse(unknownCommand.contains("carSteeringWheel"))
        XCTAssertFalse(unknownCommand.contains("Private Car"))
        XCTAssertFalse(unknownCommand.contains("rate="))
    }
}
