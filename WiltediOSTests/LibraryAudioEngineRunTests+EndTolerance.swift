import AVFoundation
import Foundation
import XCTest
@testable import WiltediOS

/// Models a decoder that refines an estimate as it reads the stream. Only its reported
/// duration differs from the generated recording. Its cursor and delegate are real.
private final class DurationEstimatePlayer: AVAudioPlayer, @unchecked Sendable {
    var estimate: TimeInterval = 300
    override var duration: TimeInterval { estimate }
}

extension LibraryAudioEngineRunTests {
    func testInvalidatedDecoderCannotMoveTheSavedPositionBeforeRearming() throws {
        let clock = TestMonotonicClock()
        let (player, engine, file) = try makeRig(seconds: 100, clock: clock)
        XCTAssertTrue(player.start(item(file), at: 23))
        let old = try XCTUnwrap(engine.decoderForTesting)
        clock.advance(5)
        old.currentTime = 28
        player.refreshPosition()
        XCTAssertEqual(player.position, 28, accuracy: 0.25)

        player.invalidatePlaybackRun()
        old.currentTime = 85
        XCTAssertTrue(old.isPlaying)
        XCTAssertEqual(engine.currentTime, 28, accuracy: 0.25)
        player.pause()
        XCTAssertEqual(player.position, 28, accuracy: 0.25)
        XCTAssertTrue(player.play())
        XCTAssertEqual(player.position, 28, accuracy: 0.25)
        player.stop()
    }

    func testRefinedDurationCanFinishWithoutAcceptingAnUnexplainedEarlyStop() async throws {
        // A reported end 1.5 s short is valid only with evidence that the estimate changed.
        try await checkEnd(liveEstimate: 298.5, finalEstimate: 298.5, expected: .ended)
        try await checkEnd(liveEstimate: 300, finalEstimate: 298.5, expected: .ended)
        try await checkEnd(liveEstimate: 299, finalEstimate: 299, observed: 297.5, expected: .ended)
        try await checkEnd(liveEstimate: 299, finalEstimate: 299, observed: 295.5, expected: .paused)
        try await checkEnd(liveEstimate: 299, finalEstimate: 299, observed: 297.5, stop: false, expected: .playing)
        try await checkEnd(liveEstimate: 299, finalEstimate: 299, start: 297.5, observed: 297.5, expected: .paused)
        try await checkEnd(liveEstimate: 300, finalEstimate: 300, expected: .paused)
        try await checkEnd(liveEstimate: 300, finalEstimate: 0, expected: .paused)
        try await checkEnd(liveEstimate: 300, finalEstimate: 40, observed: 39.5, expected: .paused)
        try await checkEnd(liveEstimate: 300, finalEstimate: 298.5, observed: 100, expected: .paused)
    }

    private func checkEnd(
        liveEstimate: TimeInterval, finalEstimate: TimeInterval, start: TimeInterval = 30,
        observed: TimeInterval = 298, stop: Bool = true,
        expected: LibraryPlayer.Status, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let clock = TestMonotonicClock()
        let (player, engine, url) = try makeRig(
            decoderFactory: { try DurationEstimatePlayer(contentsOf: $0) },
            seconds: 300, clock: clock, fileName: "\(UUID()).wav")
        defer { player.stop() }
        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        XCTAssertTrue(player.start(item(url), at: start), file: file, line: line)
        let decoder = try XCTUnwrap(engine.decoderForTesting as? DurationEstimatePlayer)
        XCTAssertEqual(player.duration, 300, accuracy: 0.01, file: file, line: line)
        clock.advance(observed - start)
        decoder.currentTime = observed
        decoder.estimate = liveEstimate
        player.refreshPosition()
        XCTAssertEqual(player.position, observed, accuracy: 0.25, file: file, line: line)
        clock.advance(0.5)
        if stop {
            decoder.stop()
            decoder.currentTime = 0
        }
        decoder.estimate = finalEstimate
        try XCTUnwrap(decoder.delegate).audioPlayerDidFinishPlaying?(decoder, successfully: true)
        await drainMainActor()
        XCTAssertEqual(player.status, expected, file: file, line: line)
        XCTAssertEqual(finishes, expected == .ended ? 1 : 0, file: file, line: line)
        if expected == .ended {
            XCTAssertEqual(player.duration, finalEstimate, accuracy: 0.01, file: file, line: line)
            XCTAssertEqual(player.position, player.duration, accuracy: 0.01, file: file, line: line)
        } else {
            XCTAssertEqual(player.position, observed, accuracy: 0.25, file: file, line: line)
        }
    }
}
