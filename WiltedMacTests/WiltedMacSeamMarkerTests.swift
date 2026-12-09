import Foundation
import XCTest
@testable import WiltedMac
import WiltedLibrary
import WiltedProducer

@MainActor
private final class SeamTestSpeaker: BulletinSpeaking {
    private(set) var startedTexts: [String] = []

    func speak(_ text: String, playbackVolume: Float, finished: @escaping @MainActor () -> Void) -> Bool {
        startedTexts.append(text)
        return true
    }

    func stop() {}
}

@MainActor
private final class SeamTestRoute: MacAudioRouteSource {
    func start(changed: @escaping @MainActor () -> Void) -> Bool { true }
    func currentRoute() -> MacAudioRoute? { MacAudioRoute(device: 1) }
    func stop() {}
}

final class WiltedMacSeamMarkerTests: XCTestCase {
    func testTheToneIsShortQuietAndFadesAtBothEnds() {
        let data = WiltedMacSeamMarkerTone.wavData()
        XCTAssertEqual(Array(data.prefix(4)), Array("RIFF".utf8))
        XCTAssertEqual(Array(data.dropFirst(8).prefix(4)), Array("WAVE".utf8))

        let samples = pcmSamples(in: data)
        XCTAssertLessThanOrEqual(abs(samples.count - Int(WiltedMacSeamMarkerTone.duration * 44_100)), 1)
        let normalized = samples.map { abs(Double($0) / Double(Int16.max)) }
        XCTAssertLessThanOrEqual(normalized.first ?? .infinity, 0.01)
        XCTAssertLessThanOrEqual(normalized.last ?? .infinity, 0.01)
        XCTAssertLessThanOrEqual(normalized.max() ?? .infinity, WiltedMacSeamMarkerTone.peakAmplitude + 0.001)
        XCTAssertGreaterThanOrEqual(normalized.max() ?? -Double.infinity, WiltedMacSeamMarkerTone.peakAmplitude - 0.01)
    }

    func testTheScheduleMarksTheNextSeamAheadAtTheListeningRate() {
        struct Case {
            let seams: [TimeInterval]
            let position: TimeInterval
            let rate: Double
            let isPlaying: Bool
            let enabled: Bool
            let lastMarked: TimeInterval?
            let seam: TimeInterval?
            let delay: TimeInterval?
        }
        let cases = [
            Case(seams: [0, 30, 90], position: 10, rate: 1, isPlaying: true, enabled: true,
                 lastMarked: nil, seam: 30, delay: 20),
            Case(seams: [0, 30, 90], position: 10, rate: 2, isPlaying: true, enabled: true,
                 lastMarked: nil, seam: 30, delay: 10),
            Case(seams: [0, 30, 90], position: 30.02, rate: 1, isPlaying: true, enabled: true,
                 lastMarked: nil, seam: 90, delay: 59.98),
            Case(seams: [0, 30, 90], position: 29.9, rate: 1, isPlaying: true, enabled: true,
                 lastMarked: 30, seam: 90, delay: 60.1),
            Case(seams: [0.2], position: 0, rate: 1, isPlaying: true, enabled: true,
                 lastMarked: nil, seam: nil, delay: nil),
            Case(seams: [30], position: 10, rate: 1, isPlaying: false, enabled: true,
                 lastMarked: nil, seam: nil, delay: nil),
            Case(seams: [30], position: 10, rate: 1, isPlaying: true, enabled: false,
                 lastMarked: nil, seam: nil, delay: nil),
            Case(seams: [30], position: 10, rate: 0, isPlaying: true, enabled: true,
                 lastMarked: nil, seam: nil, delay: nil),
            Case(seams: [90, 30], position: 10, rate: 1, isPlaying: true, enabled: true,
                 lastMarked: nil, seam: 30, delay: 20),
        ]

        for test in cases {
            let result = WiltedMacSeamMarkerSchedule.next(
                seams: test.seams, position: test.position, rate: test.rate,
                isPlaying: test.isPlaying, enabled: test.enabled, lastMarked: test.lastMarked
            )
            XCTAssertEqual(result?.seam, test.seam)
            XCTAssertEqual(result?.delay ?? 0, test.delay ?? 0, accuracy: 0.000_001)
        }
    }

    func testStartAdSeamRunsOnlyFromTheEpisodeStartAndCannotRepeat() {
        let tracker = WiltedMacAdBreakTracker()
        let revision = "episode|revision"
        let start = WiltedMacSeamMarkerSchedule.next(
            seams: [0], position: 0, rate: 1, isPlaying: true, enabled: true, lastMarked: nil)
        XCTAssertEqual(start?.seam, 0)
        XCTAssertEqual(start?.delay, 0)

        let resumedInside = WiltedMacSeamMarkerSchedule.next(
            seams: [0], position: 1, rate: 1, isPlaying: true, enabled: true, lastMarked: nil)
        XCTAssertNil(resumedInside)

        var processed = tracker
        processed.markProcessed(0, for: revision)
        let replay = WiltedMacSeamMarkerSchedule.next(
            seams: [0, 30], position: 0, rate: 1, isPlaying: true, enabled: true,
            lastMarked: nil, processedSeams: processed.processedSeams(for: revision))
        XCTAssertEqual(replay?.seam, 30)
    }

    func testRevisionIdentityFallsBackToEpisodeWhenNoPlaybackRevisionExists() {
        XCTAssertEqual(
            WiltedMacSeamMarkerSchedule.revisionKey(episodeID: "episode-a", revisionID: nil),
            "episode-a"
        )
        XCTAssertEqual(
            WiltedMacSeamMarkerSchedule.revisionKey(episodeID: "episode-a", revisionID: "revision-b"),
            "episode-a|revision-b"
        )
    }

    func testTheWakeCheckFiresOnlyWhilePlayingNearTheSeam() {
        let seam: TimeInterval = 30
        let tolerance = WiltedMacSeamMarkerSchedule.fireTolerance
        let cases = [
            (position: seam, isPlaying: true, expected: true),
            // Just inside the edge: `30 - 0.3` is not exactly 29.7 in binary floating point.
            (position: seam - tolerance + 0.001, isPlaying: true, expected: true),
            (position: seam + tolerance - 0.001, isPlaying: true, expected: true),
            (position: seam - tolerance - 0.01, isPlaying: true, expected: false),
            (position: seam + tolerance + 0.01, isPlaying: true, expected: false),
            (position: seam, isPlaying: false, expected: false),
        ]

        for test in cases {
            XCTAssertEqual(
                WiltedMacSeamMarkerSchedule.shouldFire(
                    seam: seam, livePosition: test.position, isPlaying: test.isPlaying
                ),
                test.expected
            )
        }
    }

    func testDelayedWakeRecognizesOnlyRatePlausibleContinuousCrossings() {
        XCTAssertTrue(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 42, to: 45.5, seam: 42.5, scheduledDelay: 0.5, elapsed: 3.5, rate: 1))
        XCTAssertTrue(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 42, to: 49, seam: 43, scheduledDelay: 0.25, elapsed: 3.5, rate: 2))
        XCTAssertFalse(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 42, to: 49, seam: 42.5, scheduledDelay: 0.5, elapsed: 3.5, rate: 1))
        XCTAssertFalse(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 42, to: 45.5, seam: 42.5, scheduledDelay: 0.5, elapsed: 12, rate: 1))
        XCTAssertFalse(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 45.5, to: 42, seam: 42.5, scheduledDelay: 0.5, elapsed: 3.5, rate: 1))
        XCTAssertFalse(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 42, to: 42.4, seam: 42.5, scheduledDelay: 0.5, elapsed: 1, rate: 1),
                       "a plausible delayed sample must reach this scheduled seam")
        XCTAssertTrue(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 0, to: 1, seam: 0, scheduledDelay: 0, elapsed: 1, rate: 1))
        XCTAssertFalse(WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
            from: 0.1, to: 1, seam: 0, scheduledDelay: 0, elapsed: 0.9, rate: 1))
    }

    func testDelayedObservationConsumesTheWholeCrossedSeamInterval() {
        let crossed = WiltedMacSeamMarkerSchedule.crossedSeams(
            [42.5, 43.5, 44.5, 80], from: 42, to: 45.5)
        XCTAssertEqual(crossed, [42.5, 43.5, 44.5])
        XCTAssertFalse(WiltedMacSeamMarkerSchedule.shouldFire(
            seam: 42.5, livePosition: 45.5, isPlaying: true),
                       "a delayed crossing remains silent outside the original chime window")
    }

    @MainActor
    func testDelayedScheduledWakeStartsOneBulletinBatchAfterCrossingTheSeam() async throws {
        let rig = try await makeSpeechRig()
        defer {
            rig.model.cancelSeamMarker()
            rig.playback.disableInterruptions(resuming: false)
        }

        let seam = try XCTUnwrap(rig.model.currentRemovedSpans.map(\.preparedSeconds).filter { $0 >= 3 }.min())
        await rig.model.seekPlaybackForTesting(to: seam - 5)
        let startPosition = rig.playback.livePositionSeconds
        XCTAssertEqual(rig.model.pendingSeamMarkerForTesting, seam)

        var currentDate = Date()
        var requestedDelay: TimeInterval?
        var wake: CheckedContinuation<Void, Never>?
        rig.model.seamMarkerClock.now = { currentDate }
        rig.model.seamMarkerClock.sleepOverride = { delay in
            requestedDelay = delay
            await withCheckedContinuation { wake = $0 }
        }
        rig.model.rescheduleSeamMarker()
        try await waitForSeamSleep { wake != nil }

        let rate = Double(rig.playback.playbackRate)
        let delay = try XCTUnwrap(requestedDelay)
        let elapsed = delay + 1 / rate
        currentDate = currentDate.addingTimeInterval(elapsed)
        rig.playback.backend.currentTime = seam + 1
        let scheduledWake = try XCTUnwrap(wake)
        wake = nil
        scheduledWake.resume()

        for _ in 0..<100 {
            if !rig.speaker.startedTexts.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(rig.speaker.startedTexts, ["A local headline"])
        XCTAssertEqual(rig.playback.speakingBulletin?.id, "seam-headline")
        XCTAssertEqual(rig.output.playCount, 0, "late bulletin delivery stays silent")
        XCTAssertGreaterThan(seam + 1, startPosition)
        let revisionKey = WiltedMacSeamMarkerSchedule.revisionKey(
            episodeID: try XCTUnwrap(rig.model.currentPodcastEpisodeID),
            revisionID: rig.playback.revisionID?.rawValue)
        let crossed = WiltedMacSeamMarkerSchedule.crossedSeams(
            rig.model.currentRemovedSpans.map(\.preparedSeconds), from: startPosition, to: seam + 1)
        let processed = rig.model.adBreakTracker.processedSeams(for: revisionKey)
        XCTAssertTrue(crossed.allSatisfy { processed.contains($0) })
    }

    @MainActor
    func testDelayedWakeBeforeTheSeamDoesNotStartSpeech() async throws {
        let rig = try await makeSpeechRig()
        defer {
            rig.model.cancelSeamMarker()
            rig.playback.disableInterruptions(resuming: false)
        }

        let seam = try XCTUnwrap(rig.model.currentRemovedSpans.map(\.preparedSeconds).filter { $0 >= 3 }.min())
        await rig.model.seekPlaybackForTesting(to: seam - 5)
        let startPosition = rig.playback.livePositionSeconds

        var currentDate = Date()
        var sleepCount = 0
        var requestedDelay: TimeInterval?
        var wake: CheckedContinuation<Void, Never>?
        rig.model.seamMarkerClock.now = { currentDate }
        rig.model.seamMarkerClock.sleepOverride = { delay in
            sleepCount += 1
            requestedDelay = delay
            await withCheckedContinuation { wake = $0 }
        }
        rig.model.rescheduleSeamMarker()
        try await waitForSeamSleep { wake != nil }

        let rate = Double(rig.playback.playbackRate)
        let earlyPosition = seam - 0.4
        let delay = try XCTUnwrap(requestedDelay)
        let elapsed = delay + 0.2 / rate
        currentDate = currentDate.addingTimeInterval(elapsed)
        rig.playback.backend.currentTime = earlyPosition
        let scheduledWake = try XCTUnwrap(wake)
        wake = nil
        scheduledWake.resume()

        for _ in 0..<100 {
            if sleepCount > 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sleepCount, 2, "the timer should be rescheduled for the still-ahead seam")
        XCTAssertTrue(rig.speaker.startedTexts.isEmpty)
        XCTAssertNil(rig.playback.speakingBulletin)
        XCTAssertEqual(rig.output.playCount, 0)

        let nextWake = try XCTUnwrap(wake)
        wake = nil
        nextWake.resume()
    }

    @MainActor
    func testCanceledSeamWakeCannotDeliverItsCapturedBulletinBatch() async throws {
        let rig = try await makeSpeechRig()
        defer {
            rig.model.cancelSeamMarker()
            rig.playback.disableInterruptions(resuming: false)
        }

        let seam = try XCTUnwrap(rig.model.currentRemovedSpans.map(\.preparedSeconds).filter { $0 >= 3 }.min())
        await rig.model.seekPlaybackForTesting(to: seam - 5)
        var currentDate = Date()
        var requestedDelay: TimeInterval?
        var wake: CheckedContinuation<Void, Never>?
        rig.model.seamMarkerClock.now = { currentDate }
        rig.model.seamMarkerClock.sleepOverride = { delay in
            requestedDelay = delay
            await withCheckedContinuation { wake = $0 }
        }
        rig.model.rescheduleSeamMarker()
        try await waitForSeamSleep { wake != nil }

        let delay = try XCTUnwrap(requestedDelay)
        let rate = Double(rig.playback.playbackRate)
        let scheduledWake = try XCTUnwrap(wake)
        wake = nil
        rig.model.cancelSeamMarker()
        currentDate = currentDate.addingTimeInterval(delay + 1 / rate)
        rig.playback.backend.currentTime = seam + 1
        scheduledWake.resume()
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertTrue(rig.speaker.startedTexts.isEmpty)
        XCTAssertNil(rig.playback.speakingBulletin)
        XCTAssertEqual(rig.output.playCount, 0)
    }

    func testAMarkBelongsToItsEpisodeAndARewindClearsIt() {
        let seam: TimeInterval = 30
        let episodeID = "episode-a"
        let cases: [(last: (episodeID: String, seconds: TimeInterval)?, episodeID: String, position: TimeInterval, expected: TimeInterval?)] = [
            (last: nil, episodeID: episodeID, position: seam, expected: nil),
            (last: (episodeID: episodeID, seconds: seam), episodeID: episodeID, position: seam + 1, expected: seam),
            (last: (episodeID: episodeID, seconds: seam), episodeID: episodeID,
             position: seam - WiltedMacSeamMarkerSchedule.rewindAllowance + 0.01, expected: seam),
            (last: (episodeID: episodeID, seconds: seam), episodeID: episodeID,
             position: seam - WiltedMacSeamMarkerSchedule.rewindAllowance - 0.01, expected: nil),
            (last: (episodeID: episodeID, seconds: seam), episodeID: "episode-b", position: seam, expected: nil),
        ]

        for test in cases {
            XCTAssertEqual(
                WiltedMacSeamMarkerSchedule.effectiveLastMarked(
                    test.last, episodeID: test.episodeID, position: test.position
                ),
                test.expected
            )
        }
    }

    @MainActor
    func testAPreparedEpisodeSchedulesItsFirstCutAndTheSwitchClearsIt() async throws {
        let root = wiltedTemporaryDirectory("seam-marker")

        let model = WiltedMacModel(
            arguments: [
                "--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts",
                "--wilted-ui-fixture-prepared", "--wilted-ui-fixture-long-transcript",
            ],
            stateDirectoryOverride: root,
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        XCTAssertTrue(
            model.seamMarkerOutput is WiltedMacSilentSeamMarkerOutput,
            "tests and fixtures must never sound"
        )

        let episode = try XCTUnwrap(model.episodes.first)
        model.playEpisode(episode)
        for _ in 0..<100 {
            if model.isPlaying, !model.currentRemovedSpans.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isPlaying, "fixture playback must report playing")
        XCTAssertFalse(model.currentRemovedSpans.isEmpty, "prepared fixture must provide removed spans")

        model.refreshPlaybackReadout()
        let firstSeam = try XCTUnwrap(model.currentRemovedSpans.map(\.preparedSeconds).filter { $0 >= 0.5 }.min())
        XCTAssertEqual(model.pendingSeamMarkerForTesting, firstSeam)
        let scheduledTasks = model.seamMarkerScheduleCountForTesting
        model.refreshPlaybackReadout(preservingSeamDeadline: true)
        XCTAssertEqual(model.seamMarkerScheduleCountForTesting, scheduledTasks,
                       "elapsed readout refreshes preserve the unchanged seam deadline")

        model.setPlaybackRate(1.5)
        XCTAssertGreaterThan(model.seamMarkerScheduleCountForTesting, scheduledTasks,
                             "a rate change replans the seam deadline immediately")

        model.marksRemovedAds = false
        XCTAssertNil(model.pendingSeamMarkerForTesting)

        model.marksRemovedAds = true
        model.togglePlayback()
        for _ in 0..<100 {
            if !model.isPlaying { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isPlaying, "fixture playback must pause")
        XCTAssertNil(model.pendingSeamMarkerForTesting)
    }

    @MainActor
    func testTheMarkerPreferenceDefaultsOnAndPersists() {
        let root = wiltedTemporaryDirectory("seam-marker")

        let preferences = WiltedMacTestPreferences.ephemeral()
        let first = WiltedMacModel(stateDirectoryOverride: root, preferences: preferences)
        XCTAssertTrue(first.marksRemovedAds)
        first.marksRemovedAds = false

        let second = WiltedMacModel(stateDirectoryOverride: root, preferences: preferences)
        XCTAssertFalse(second.marksRemovedAds)
    }

    @MainActor
    func testTheMarkerSoundsOnceAtTheSeamAndAgainAfterARewind() async throws {
        let root = wiltedTemporaryDirectory("seam-marker")

        let model = WiltedMacModel(
            arguments: [
                "--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts",
                "--wilted-ui-fixture-prepared", "--wilted-ui-fixture-long-transcript",
            ],
            stateDirectoryOverride: root,
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let output = try XCTUnwrap(model.seamMarkerOutput as? WiltedMacSilentSeamMarkerOutput)

        let episode = try XCTUnwrap(model.episodes.first)
        model.playEpisode(episode)
        for _ in 0..<100 {
            if model.isPlaying, !model.currentRemovedSpans.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isPlaying, "fixture playback must report playing")
        let seam = try XCTUnwrap(model.currentRemovedSpans.map(\.preparedSeconds).filter { $0 >= 0.5 }.min())

        await model.seekPlaybackForTesting(to: seam - 0.1)
        // A 0.1 s wake; the wider budget is for a loaded gate host, not the marker.
        for _ in 0..<300 {
            if output.playCount == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(output.playCount, 1)
        XCTAssertNotEqual(model.pendingSeamMarkerForTesting, seam)

        try await Task.sleep(for: .milliseconds(400))
        model.refreshPlaybackReadout()
        XCTAssertEqual(output.playCount, 1)

        await model.seekPlaybackForTesting(to: max(0, seam - 5))
        XCTAssertEqual(model.pendingSeamMarkerForTesting, seam)
    }

    private func pcmSamples(in data: Data) -> [Int16] {
        let bytes = Array(data)
        guard bytes.count >= 44 else { return [] }
        return stride(from: 44, to: bytes.count - 1, by: 2).map { index in
            Int16(bitPattern: UInt16(bytes[index]) | UInt16(bytes[index + 1]) << 8)
        }
    }

    @MainActor
    private func makeSpeechRig() async throws -> (
        model: WiltedMacModel,
        playback: PlaybackController,
        speaker: SeamTestSpeaker,
        output: WiltedMacSilentSeamMarkerOutput
    ) {
        let model = WiltedMacModel(
            arguments: [
                "--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts",
                "--wilted-ui-fixture-prepared", "--wilted-ui-fixture-long-transcript",
            ],
            stateDirectoryOverride: wiltedTemporaryDirectory("seam-wake"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let episode = try XCTUnwrap(model.episodes.first)
        model.playEpisode(episode)
        for _ in 0..<100 {
            if model.isPlaying, !model.currentRemovedSpans.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        let playback = try XCTUnwrap(model.playback)
        let speaker = SeamTestSpeaker()
        XCTAssertTrue(playback.enableInterruptions(speaker: speaker, routeSource: SeamTestRoute()))
        let now = Date()
        playback.deliverBulletin(try Bulletin(
            id: "seam-headline", kind: .headline, text: "A local headline",
            issuedAt: now, expiresAt: now.addingTimeInterval(3_600)
        ))
        return (
            model,
            playback,
            speaker,
            try XCTUnwrap(model.seamMarkerOutput as? WiltedMacSilentSeamMarkerOutput)
        )
    }

    @MainActor
    private func waitForSeamSleep(isReady: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            if isReady() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("scheduled seam timer did not reach its injected clock")
    }
}
