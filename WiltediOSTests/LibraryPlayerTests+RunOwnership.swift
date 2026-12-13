import Foundation
import WiltedDomain
import XCTest
@testable import WiltediOS

extension LibraryPlayerTests {
    func testDuplicateInterruptionBeganPreservesResumeIntent() {
        let rig = makeRig()
        XCTAssertTrue(rig.player.start(item, at: 20))
        rig.events.send(.interruptionBegan)
        rig.events.send(.interruptionBegan)
        rig.events.send(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertTrue(rig.engine.isPlaying)
    }

    func testRemotePauseAndRouteLossCancelRepeatedInterruptionResume() throws {
        for cancel in ["remote-pause", "route-loss"] {
            let rig = makeRig()
            XCTAssertTrue(rig.player.start(item, at: 20))
            rig.events.send(.interruptionBegan)
            if cancel == "remote-pause" {
                XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.pause))
            } else {
                rig.events.send(.routeLost)
            }
            rig.events.send(.interruptionBegan)
            rig.events.send(.interruptionEnded(shouldResume: true))
            XCTAssertEqual(rig.player.status, .paused, cancel)
            XCTAssertFalse(rig.engine.isPlaying, cancel)
        }
    }

    func testReplacementDuringEngineStopGraceRetainsOutgoingPlayhead() {
        let rig = makeRig()
        var saved: TimeInterval?
        rig.player.onWillReplaceItem = { _, position in saved = position }
        XCTAssertTrue(rig.player.start(item, at: 300))
        rig.engine.isPlaying = false
        rig.engine.currentTime = 0
        rig.player.refreshPosition()
        let next = LibraryPlayer.Item(entryID: try! ItemID(rawValue: "second-item"), title: "Second",
            showTitle: "Show", fileURL: item.fileURL)
        XCTAssertTrue(rig.player.start(next, at: 10))
        XCTAssertEqual(saved, 300)
        rig.player.stop()
    }

    func testSpeechHeldReplacementRetainsOutgoingPlayhead() {
        let rig = makeRig()
        var saved: TimeInterval?
        rig.player.onWillReplaceItem = { _, position in saved = position }
        XCTAssertTrue(rig.player.start(item, at: 300))
        rig.engine.currentTime = 320
        XCTAssertTrue(rig.player.holdForSpeech(title: "Bulletin"))
        rig.engine.currentTime = 0
        let next = LibraryPlayer.Item(entryID: try! ItemID(rawValue: "second-item"), title: "Second",
            showTitle: "Show", fileURL: item.fileURL)
        XCTAssertTrue(rig.player.start(next, at: 10))
        XCTAssertEqual(saved, 320)
        rig.player.stop()
    }

    func testRouteLossPausesAndNeverResumesByItself() {
        let rig = makeRig()
        rig.player.start(item)
        rig.events.send(.routeLost)
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertEqual(rig.nowPlaying.updates.last?.rate, 0)
        rig.events.send(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(rig.player.status, .paused)
    }

    // MARK: Remote commands, completion, stop

    func testRemoteCommandsDriveTheTransport() throws {
        let rig = makeRig()
        rig.player.start(item, at: 100)
        let handler = try XCTUnwrap(rig.remote.handler)
        XCTAssertTrue(handler(.pause))
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertTrue(handler(.play))
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertTrue(handler(.togglePlayPause))
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertTrue(handler(.skipForward(30)))
        XCTAssertEqual(rig.engine.currentTime, 130)
        XCTAssertTrue(handler(.skipBackward(15)))
        XCTAssertEqual(rig.engine.currentTime, 115)
        XCTAssertTrue(handler(.seek(to: 500)))
        XCTAssertEqual(rig.engine.currentTime, 500)
    }

    func testRemoteCommandsDoNothingWithoutAnItem() {
        let rig = makeRig()
        XCTAssertFalse(rig.player.handle(.play))
        XCTAssertEqual(rig.player.status, .idle)
    }

    func testNaturalCompletionEndsAndPlayAgainStartsOver() async {
        let rig = makeRig()
        rig.player.start(item, at: 590)
        rig.engine.finishNaturally()
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(rig.player.position, 600)
        XCTAssertEqual(rig.nowPlaying.updates.last?.rate, 0)
        rig.player.play()
        XCTAssertEqual(rig.engine.currentTime, 0)
        XCTAssertEqual(rig.player.status, .playing)
    }

    func testQueuedSameItemCompletionIsSupersededBySeekAndPlayButNewRunCanFinish() async {
        let rig = makeRig()
        var finishes = 0
        rig.player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(rig.player.start(item, at: 599))
        let queuedEOF = rig.engine.queuedFinish()
        rig.player.seek(to: 30)
        XCTAssertTrue(rig.player.play())
        queuedEOF()
        await drainMainActor()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.player.position, 30)
        XCTAssertEqual(finishes, 0)

        rig.engine.finishNaturally()
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testRemotePlayInvalidatesCompletionBeforeAdmissionAwaits() async throws {
        let rig = makeRig()
        var finishes = 0
        rig.player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(rig.player.start(item, at: 599))
        let oldRun = try XCTUnwrap(rig.engine.activeRunID)
        var releaseAdmission: CheckedContinuation<Bool, Never>?
        rig.player.authorizePlayback = { _ in
            await withCheckedContinuation { releaseAdmission = $0 }
        }

        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        await waitUntil { releaseAdmission != nil }
        rig.engine.reportCompletion(forRun: oldRun, successfully: true)
        await drainMainActor()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(finishes, 0)

        releaseAdmission?.resume(returning: true)
        await waitUntil { rig.session.activations == 2 }
        rig.engine.finishNaturally()
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testOldDecoderSuccessAndFailureCannotAffectNewSameItemRun() async {
        for succeeds in [true, false] {
            let rig = makeRig()
            var finishes = 0
            rig.player.onFinished = { _, _ in finishes += 1 }
            XCTAssertTrue(rig.player.start(item, at: 599))
            let oldRun = try! XCTUnwrap(rig.engine.activeRunID)
            rig.player.seek(to: 30)
            XCTAssertTrue(rig.player.play())
            rig.engine.reportCompletion(forRun: oldRun, successfully: succeeds)
            await drainMainActor()
            XCTAssertEqual(rig.player.status, .playing)
            XCTAssertEqual(rig.player.position, 30)
            XCTAssertEqual(finishes, 0)

            rig.engine.finishNaturally()
            await waitUntil { rig.player.status == .ended }
            XCTAssertEqual(finishes, 1)
        }
    }

    func testUnannouncedEngineStopWithCursorResetPreservesPlayheadAcrossPauseHoldAndReplacement() {
        for boundary in ["pause", "speech-hold", "replace"] {
            let rig = makeRig()
            var replacedPosition: TimeInterval?
            rig.player.onWillReplaceItem = { _, position in replacedPosition = position }
            XCTAssertTrue(rig.player.start(item, at: 230))
            rig.engine.isPlaying = false
            rig.engine.currentTime = 0

            switch boundary {
            case "pause":
                rig.player.pause()
                XCTAssertEqual(rig.player.status, .paused)
                XCTAssertEqual(rig.player.position, 230)
            case "speech-hold":
                XCTAssertTrue(rig.player.holdForSpeech(title: "Bulletin"))
                XCTAssertEqual(rig.player.position, 230)
                rig.player.releaseSpeechHold(resume: true)
                XCTAssertEqual(rig.player.status, .playing)
                XCTAssertEqual(rig.player.position, 230)
                XCTAssertEqual(rig.engine.currentTime, 230)
            default:
                let next = LibraryPlayer.Item(
                    entryID: try! ItemID(rawValue: "second-item"), title: "Second",
                    showTitle: "Show", fileURL: item.fileURL)
                XCTAssertTrue(rig.player.start(next, at: 15))
                XCTAssertEqual(replacedPosition, 230)
            }
            rig.player.stop()
        }
    }

}
