import AVFoundation
import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

private final class DecoderFactoryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCalls = 0

    var calls: Int { lock.withLock { storedCalls } }

    func make(_ url: URL) throws -> AVAudioPlayer {
        lock.withLock { storedCalls += 1 }
        return try AVAudioPlayer(contentsOf: url)
    }
}

@MainActor
final class LibraryAudioEngineRunTests: XCTestCase {
    var scratch: URL!

    override func setUp() async throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("audio-run-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    func testFirstTaggedRunReplacesDecoderUsedForUntaggedPlayback() throws {
        let factory = DecoderFactoryCounter()
        let (_, engine, file) = try makeRig(decoderFactory: factory.make)
        try engine.load(url: file, completionGeneration: 7)
        let oldDecoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertTrue(engine.play())
        engine.pause()

        XCTAssertTrue(engine.setPlaybackRunID(1))
        XCTAssertEqual(factory.calls, 2)
        XCTAssertFalse(engine.decoderForTesting === oldDecoder)
    }

    func testFirstArmReusesLoadedDecoderAndStaleOldDecoderCannotFinishNewRun() async throws {
        let factory = DecoderFactoryCounter()
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(decoderFactory: factory.make, clock: clock)
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 0))
        XCTAssertEqual(factory.calls, 1, "the loaded, prepared decoder is reused for its first run")
        let oldDecoder = try XCTUnwrap(engine.decoderForTesting)

        player.pause()
        player.seek(to: 0.5)
        XCTAssertTrue(player.play())
        XCTAssertEqual(factory.calls, 2, "a later run gets a decoder with fresh callback identity")
        let newDecoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertFalse(oldDecoder === newDecoder, "A new playback run needs its own decoder identity")

        try XCTUnwrap(oldDecoder.delegate).audioPlayerDidFinishPlaying?(oldDecoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .playing)
        XCTAssertEqual(player.position, 0.5, accuracy: 0.05)
        XCTAssertEqual(finishes, 0)

        clock.advance(1.5)
        newDecoder.currentTime = 1.95
        XCTAssertEqual(engine.currentTime, 1.95, accuracy: 0.05)
        newDecoder.stop()
        newDecoder.currentTime = 0
        try XCTUnwrap(newDecoder.delegate).audioPlayerDidFinishPlaying?(newDecoder, successfully: true)
        await waitUntil { player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testNaturalEOFDuringSpeechHoldCompletesAfterTheHeadline() async throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(clock: clock)
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 0))
        let decoder = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(2.0)
        decoder.currentTime = 1.95
        XCTAssertEqual(engine.currentTime, 1.95, accuracy: 0.05)
        XCTAssertTrue(player.holdForSpeech(title: "Headline"))

        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .playing)
        XCTAssertNotNil(player.speechHold)
        XCTAssertEqual(finishes, 0)

        player.releaseSpeechHold(resume: true)
        XCTAssertEqual(player.status, .ended)
        XCTAssertEqual(finishes, 1)
        XCTAssertFalse(engine.isPlaying)
    }

    func testEOFQueuedByDecoderBeforeSpeechReleaseIsNotLost() async throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(clock: clock)
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 0))
        let decoder = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(2.0)
        decoder.currentTime = 1.95
        XCTAssertEqual(engine.currentTime, 1.95, accuracy: 0.05)
        XCTAssertTrue(player.holdForSpeech(title: "Headline"))

        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        player.releaseSpeechHold(resume: true)
        await drainMainActor()

        XCTAssertEqual(player.status, .ended)
        XCTAssertEqual(finishes, 1)
        XCTAssertFalse(engine.isPlaying)
    }

    // MARK: - Premature finish guard on real AVAudioPlayerDelegate

    func testPrematureMidItemSuccessBeforeAndAfterRouteLossPausesAtSavedSpotAndResumes() async throws {
        for callbackBeforeRouteLoss in [true, false] {
            for bogusCursor in [0.0, 100.0] {
                let clock = TestMonotonicClock()
                let events = PlayerFakeEvents()
                let (player, engine, file) = try makeRig(
                    seconds: 100, clock: clock, events: events,
                    fileName: "episode-\(callbackBeforeRouteLoss)-\(Int(bogusCursor)).wav")
                var finishes = 0
                player.onFinished = { _, _ in finishes += 1 }
                XCTAssertTrue(player.start(item(file), at: 23))
                let decoder = try XCTUnwrap(engine.decoderForTesting)

                clock.advance(2.0)
                decoder.stop()
                decoder.currentTime = bogusCursor
                // Intervening engine read before callback delivery must keep the last credible playhead.
                XCTAssertEqual(engine.currentTime, 23, accuracy: 0.25)

                if callbackBeforeRouteLoss {
                    try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
                    await drainMainActor()
                    XCTAssertEqual(player.status, .paused, "stopped premature run pauses without waiting for route loss")
                    XCTAssertEqual(player.position, 23, accuracy: 0.25)
                    XCTAssertEqual(finishes, 0)
                    XCTAssertNil(player.naturalCompletion(after: entryID))

                    events.send(.routeLost)
                } else {
                    events.send(.routeLost)
                    XCTAssertEqual(player.status, .paused)
                    XCTAssertEqual(player.position, 23, accuracy: 0.25)

                    try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
                    await drainMainActor()
                }

                XCTAssertEqual(player.status, .paused)
                XCTAssertEqual(player.position, 23, accuracy: 0.25)
                XCTAssertEqual(finishes, 0)
                XCTAssertNil(player.naturalCompletion(after: entryID))

                XCTAssertTrue(player.play())
                XCTAssertEqual(player.status, .playing)
                XCTAssertEqual(player.position, 23, accuracy: 0.25)
                XCTAssertEqual(engine.currentTime, 23, accuracy: 0.25)
                XCTAssertEqual(finishes, 0)
                player.stop()
            }
        }
    }

    func testInterveningReadsAndCredibleProgressRefinementSurviveDecoderStopAndReset() async throws {
        for action in ["tick", "pause", "replace", "speech-hold"] {
            let clock = TestMonotonicClock()
            let (player, engine, file) = try makeRig(
                seconds: 100, clock: clock, fileName: "intervening-\(action).wav")
            var replacedAt: TimeInterval?
            player.onWillReplaceItem = { _, pos in replacedAt = pos }
            XCTAssertTrue(player.start(item(file), at: 23))
            let decoder = try XCTUnwrap(engine.decoderForTesting)

            // Refine progress during live playback, and verify an impossible jump is ignored.
            clock.advance(17.0)
            decoder.currentTime = 40.0
            XCTAssertEqual(engine.currentTime, 40.0, accuracy: 0.25)
            decoder.currentTime = 99.0
            XCTAssertEqual(engine.currentTime, 40.0, accuracy: 0.25, "uncredible cursor jump cannot advance bounds")

            // Output loss stops the decoder and resets its cursor before main-actor callback delivery.
            decoder.stop()
            decoder.currentTime = 0
            try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)

            switch action {
            case "tick":
                player.refreshPosition()
                XCTAssertEqual(player.position, 23, accuracy: 0.25, "stopped tick never copies a reset cursor")
                await drainMainActor()
                XCTAssertEqual(player.status, .paused)
                XCTAssertEqual(player.position, 40, accuracy: 0.25)
            case "pause":
                player.pause()
                XCTAssertEqual(player.position, 40, accuracy: 0.25)
                await drainMainActor()
                XCTAssertEqual(player.status, .paused)
                XCTAssertEqual(player.position, 40, accuracy: 0.25)
            case "replace":
                let second = LibraryPlayer.Item(
                    entryID: try ItemID(rawValue: "replacement-entry"),
                    title: "Next", showTitle: "Show", fileURL: file)
                XCTAssertTrue(player.start(second, at: 5))
                XCTAssertEqual(try XCTUnwrap(replacedAt), 40, accuracy: 0.25)
                await drainMainActor()
                XCTAssertEqual(player.status, .playing)
                XCTAssertEqual(player.position, 5, accuracy: 0.25)
            default:
                XCTAssertTrue(player.holdForSpeech(title: "Bulletin"))
                XCTAssertEqual(player.position, 40, accuracy: 0.25)
                await drainMainActor()
                XCTAssertNotNil(player.speechHold, "premature finish never cancels a valid speech hold")
                XCTAssertEqual(player.position, 40, accuracy: 0.25)
                player.releaseSpeechHold(resume: true)
                XCTAssertEqual(player.status, .playing)
                XCTAssertEqual(player.position, 40, accuracy: 0.25)
            }
            player.stop()
        }
    }

    func testRecentCredibleProgressBoundsLongElapsedWhenCursorStallsBeforeStop() async throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(
            seconds: 100, clock: clock, fileName: "stalled-progress.wav")
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 23))
        let decoder = try XCTUnwrap(engine.decoderForTesting)

        clock.advance(80)
        decoder.currentTime = 35
        player.refreshPosition()
        XCTAssertEqual(player.position, 35, accuracy: 0.25)
        clock.advance(0.5)
        decoder.currentTime = 98
        player.refreshPosition()
        XCTAssertEqual(player.position, 35, accuracy: 0.25, "A fresh jump cannot erase the observed stall")
        clock.advance(2.5)
        decoder.stop()
        decoder.currentTime = 0
        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        await drainMainActor()

        XCTAssertEqual(player.status, .paused)
        XCTAssertEqual(player.position, 35, accuracy: 0.25)
        XCTAssertEqual(finishes, 0)
        XCTAssertNil(player.naturalCompletion(after: entryID))

        XCTAssertTrue(player.play())
        XCTAssertEqual(player.status, .playing)
        XCTAssertEqual(player.position, 35, accuracy: 0.25)
        XCTAssertEqual(engine.currentTime, 35, accuracy: 0.25)
        XCTAssertEqual(finishes, 0)
        player.stop()
    }

    func testForwardSkipDuringPlaybackContinuesProgressAndFinishesOnce() async throws {
        try await verifyForwardSeek(throughPlayer: true)
    }

    func testExplicitEngineTimeChangeRebasesLiveProgressAndFinishesOnce() async throws {
        try await verifyForwardSeek(throughPlayer: false)
    }

    private func verifyForwardSeek(throughPlayer: Bool) async throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(seconds: 100, clock: clock, fileName: "forward-seek.wav")
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 23))
        let first = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(5)
        first.currentTime = 28
        player.refreshPosition()
        XCTAssertEqual(player.position, 28, accuracy: 0.25)
        if throughPlayer { player.skip(by: 30) } else { engine.currentTime = 58 }
        let current = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertEqual(first !== current, throughPlayer)
        clock.advance(10)
        current.currentTime = 68
        player.refreshPosition()
        XCTAssertEqual(player.position, 68, accuracy: 0.25)
        clock.advance(32)
        current.stop()
        current.currentTime = 0
        try XCTUnwrap(current.delegate).audioPlayerDidFinishPlaying?(current, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .ended)
        XCTAssertEqual(finishes, 1)
    }

    func testElapsedSufficientAtMaximumRateButShortAtActualRateIsRejectedWhileRateChangeSucceeds() async throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(seconds: 100, clock: clock, fileName: "rate-bound.wav")
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }

        // 77 s remain at 1.0x. 45 s would finish at 2.0x (90 s), but is 32 s short at actual 1.0x.
        XCTAssertTrue(player.start(item(file), at: 23))
        let firstDecoder = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(45.0)
        firstDecoder.stop()
        firstDecoder.currentTime = 100.0
        try XCTUnwrap(firstDecoder.delegate).audioPlayerDidFinishPlaying?(firstDecoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .paused)
        XCTAssertEqual(finishes, 0)

        // Direct engine rate above PlaybackSpeeds.range.upperBound (2.0x) is capped at 2.0x.
        XCTAssertTrue(player.play())
        engine.rate = 8.0
        let cappedDecoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertEqual(engine.rate, 2)
        XCTAssertEqual(cappedDecoder.rate, engine.rate)
        clock.advance(20.0) // 20 * 2.0 = 40 s < 77 s remaining
        cappedDecoder.stop()
        cappedDecoder.currentTime = 0
        try XCTUnwrap(cappedDecoder.delegate).audioPlayerDidFinishPlaying?(cappedDecoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .paused)
        XCTAssertEqual(finishes, 0)

        // Resume at 1.0x for 27 s (23 -> 50), then switch to 2.0x for 25 s (50 -> 100): genuine finish.
        player.setRate(1.0)
        XCTAssertTrue(player.play())
        let completingDecoder = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(27.0)
        completingDecoder.currentTime = 50
        XCTAssertEqual(engine.currentTime, 50, accuracy: 0.25)
        player.setRate(2.0)
        clock.advance(25.0)
        completingDecoder.currentTime = 99.9
        XCTAssertEqual(engine.currentTime, 99.9, accuracy: 0.25)
        completingDecoder.stop()
        completingDecoder.currentTime = 0
        try XCTUnwrap(completingDecoder.delegate).audioPlayerDidFinishPlaying?(completingDecoder, successfully: true)
        await waitUntil { player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testSpeechHoldExcludesHeldTimeAndCannotConsumePrematureCompletion() async throws {
        for releaseSynchronously in [false, true] {
            let clock = TestMonotonicClock()
            let (player, engine, file) = try makeRig(
                seconds: 100, clock: clock, fileName: "held-\(releaseSynchronously).wav")
            var finishes = 0
            player.onFinished = { _, _ in finishes += 1 }
            XCTAssertTrue(player.start(item(file), at: 23))
            let decoder = try XCTUnwrap(engine.decoderForTesting)

            clock.advance(5.0)
            XCTAssertTrue(player.holdForSpeech(title: "Headline"))
            // 300 s of spoken bulletin time must not count toward media playback.
            clock.advance(300.0)
            decoder.stop()
            decoder.currentTime = 0
            let heldRun = try XCTUnwrap(player.speechHeldRunID)
            try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
            XCTAssertFalse(engine.consumeSuccessfulCompletion(for: heldRun))

            if releaseSynchronously {
                player.releaseSpeechHold(resume: true)
                await drainMainActor()
            } else {
                await drainMainActor()
                XCTAssertNotNil(player.speechHold)
                XCTAssertNil(player.deferredSpeechEOF)
                player.releaseSpeechHold(resume: true)
            }

            XCTAssertEqual(player.status, .playing)
            XCTAssertTrue(engine.isPlaying)
            XCTAssertEqual(player.position, 23, accuracy: 0.25)
            XCTAssertEqual(finishes, 0)
            player.stop()
        }
    }

    func testDecoderStillPlayingKeepsPlayingAfterSpuriousCallbackAndLaterFinishesOnce() async throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(seconds: 100, clock: clock, fileName: "still-playing.wav")
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(file), at: 23))
        let decoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertTrue(decoder.isPlaying)

        clock.advance(2.0)
        decoder.currentTime = 25
        XCTAssertEqual(engine.currentTime, 25, accuracy: 0.25)
        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .playing)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(finishes, 0)

        clock.advance(75.0)
        decoder.stop()
        decoder.currentTime = 0
        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        await waitUntil { player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testGenuineDelayedWrappedEndCompletesOnceAndRepeatSeekAndFailureStayIsolated() async throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(
            seconds: 100, clock: clock, engineStopGrace: .zero, fileName: "wrapped-end.wav")
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }

        // Near-end start, cursor wraps to 0 on natural stop, auto-pause grace fires before callback arrives.
        XCTAssertTrue(player.start(item(file), at: 99))
        let firstDecoder = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(1.0)
        firstDecoder.stop()
        firstDecoder.currentTime = 0
        player.refreshPosition()
        XCTAssertEqual(player.status, .paused, "stop grace auto-paused while delegate delivery is still pending")

        try XCTUnwrap(firstDecoder.delegate).audioPlayerDidFinishPlaying?(firstDecoder, successfully: true)
        await waitUntil { player.status == .ended }
        XCTAssertEqual(player.position, 100)
        XCTAssertEqual(finishes, 1)

        // Duplicate callback on the finished decoder cannot complete a second time.
        try XCTUnwrap(firstDecoder.delegate).audioPlayerDidFinishPlaying?(firstDecoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(finishes, 1)

        // Repeat from .ended starts at 0 on a new decoder; first decoder's stale callbacks cannot affect it.
        XCTAssertTrue(player.play())
        let repeatDecoder = try XCTUnwrap(engine.decoderForTesting)
        XCTAssertFalse(repeatDecoder === firstDecoder)
        XCTAssertEqual(player.position, 0, accuracy: 0.25)

        try XCTUnwrap(firstDecoder.delegate).audioPlayerDidFinishPlaying?(firstDecoder, successfully: true)
        try XCTUnwrap(firstDecoder.delegate).audioPlayerDidFinishPlaying?(firstDecoder, successfully: false)
        await drainMainActor()
        XCTAssertEqual(player.status, .playing)
        XCTAssertEqual(finishes, 1)

        // Premature callback on the repeated run is rejected.
        clock.advance(1.0)
        repeatDecoder.stop()
        repeatDecoder.currentTime = 0
        try XCTUnwrap(repeatDecoder.delegate).audioPlayerDidFinishPlaying?(repeatDecoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, .paused)
        XCTAssertEqual(finishes, 1)

        // Seek near end, resume, experience an explicit decode failure (successfully: false), then resume to valid EOF.
        player.seek(to: 98)
        XCTAssertTrue(player.play())
        XCTAssertEqual(engine.currentTime, 98, accuracy: 0.25, "the new run starts from the seek target")
        let failingDecoder = try XCTUnwrap(engine.decoderForTesting)
        failingDecoder.stop()
        failingDecoder.currentTime = 0
        try XCTUnwrap(failingDecoder.delegate).audioPlayerDidFinishPlaying?(failingDecoder, successfully: false)
        await drainMainActor()
        XCTAssertEqual(player.status, .paused)
        XCTAssertEqual(player.position, 98, accuracy: 0.25)
        XCTAssertEqual(finishes, 1)

        XCTAssertTrue(player.play())
        let finalDecoder = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(2.0)
        finalDecoder.stop()
        finalDecoder.currentTime = 0
        try XCTUnwrap(finalDecoder.delegate).audioPlayerDidFinishPlaying?(finalDecoder, successfully: true)
        await waitUntil { player.status == .ended }
        XCTAssertEqual(finishes, 2)
    }


    func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<100 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition())
    }
}
