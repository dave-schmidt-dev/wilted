import AVFoundation
import CoreAudio
import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

/// Real `AVAudioPlayerBackend` end-of-episode tests at volume 0 over short silent WAV files (plan D7).
///
/// Calling `AVAudioPlayer.play()` wakes the host audio output device, so these cases skip unless
/// `WILTED_REAL_AUDIO_TESTS=1` is set (by the pre-push Producer gate leg or an explicit check).
/// When no audio output route exists, each case skips with the exact message `no audio output route`.
@MainActor
final class PlaybackControllerRealAudioEOFTests: XCTestCase {
    @MainActor
    private final class ImmediateBulletinSpeaker: BulletinSpeaking {
        private var pending: Task<Void, Never>?
        private(set) var spoken: [String] = []
        var onDidFinish: (@MainActor () -> Void)?

        func speak(_ text: String, playbackVolume: Float, finished: @escaping @MainActor () -> Void) -> Bool {
            stop()
            spoken.append(text)
            pending = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                self.pending = nil
                finished()
                self.onDidFinish?()
            }
            return true
        }

        func stop() {
            pending?.cancel()
            pending = nil
        }
    }

    @MainActor
    private final class RealClipBulletinSpeaker: BulletinSpeaking {
        let clip: AVAudioPlayer
        private(set) var stopCount = 0
        private var finished: (@MainActor () -> Void)?

        init(url: URL) throws {
            clip = try AVAudioPlayer(contentsOf: url)
            clip.volume = 0
        }

        func speak(_ text: String, playbackVolume: Float, finished: @escaping @MainActor () -> Void) -> Bool {
            self.finished = finished
            return clip.play()
        }

        func stop() {
            stopCount += 1
            finished = nil
            clip.stop()
        }
    }

    private final class DeferredBulletinSpeaker: BulletinSpeaking {
        private(set) var spoken: [String] = []
        private var pending: (@MainActor () -> Void)?
        var isSpeaking: Bool { pending != nil }

        func speak(_ text: String, playbackVolume: Float, finished: @escaping @MainActor () -> Void) -> Bool {
            spoken.append(text)
            pending = finished
            return true
        }

        func stop() { pending = nil }

        func finishSpeaking() {
            let finished = pending
            pending = nil
            finished?()
        }
    }

    @MainActor
    private final class DelayedRealEOFBackend: PlaybackRunAwareBackend {
        struct EOF: Sendable {
            let generation: UInt64
            let runID: UInt64?
            let successfully: Bool
        }

        let decoder: AVAudioPlayerBackend
        var completionHandler: (@MainActor @Sendable (UInt64, Bool) -> Void)?
        var runCompletionHandler: (@MainActor @Sendable (UInt64, UInt64?, Bool) -> Void)?
        var onCapturedEOF: (@MainActor () -> Void)?
        private(set) var capturedEOF: EOF?
        private var reportsPlaying = false

        var duration: TimeInterval { decoder.duration }
        var currentTime: TimeInterval {
            get { decoder.currentTime }
            set { decoder.currentTime = newValue }
        }
        var isPlaying: Bool { reportsPlaying }
        var rate: Float {
            get { decoder.rate }
            set { decoder.rate = newValue }
        }
        var volume: Float {
            get { decoder.volume }
            set { decoder.volume = newValue }
        }
        var loadedGeneration: UInt64 { decoder.loadedGeneration }

        init(decoder: AVAudioPlayerBackend) {
            self.decoder = decoder
            decoder.runCompletionHandler = { [weak self] generation, runID, successfully in
                guard let self else { return }
                self.capturedEOF = EOF(generation: generation, runID: runID, successfully: successfully)
                self.onCapturedEOF?()
            }
        }

        func load(url: URL) throws {
            try decoder.load(url: url)
            reportsPlaying = false
        }

        @discardableResult func play() -> Bool {
            reportsPlaying = decoder.play()
            return reportsPlaying
        }

        func pause() {
            reportsPlaying = false
            decoder.pause()
        }

        func stop() {
            reportsPlaying = false
            decoder.stop()
        }

        func setPlaybackRunID(_ runID: UInt64?) { decoder.setPlaybackRunID(runID) }

        func deliverCapturedEOF() {
            guard let event = capturedEOF else { return }
            if let runCompletionHandler {
                runCompletionHandler(event.generation, event.runID, event.successfully)
            } else {
                completionHandler?(event.generation, event.successfully)
            }
        }
    }

    private struct Rig {
        let store: LocalLibraryStore
        let backend: AVAudioPlayerBackend
        let delayedEOFBackend: DelayedRealEOFBackend?
        let controller: PlaybackController
        let episodeIDs: [ItemID]
        let revisions: [StoredAudioRevision]
        let root: URL
    }

    private var activeRigs: [(controller: PlaybackController, backend: AVAudioPlayerBackend)] = []
    private var ownedDirectories: [URL] = []

    override func tearDown() async throws {
        for entry in activeRigs {
            entry.controller.disableInterruptions(resuming: false)
            entry.backend.stop()
        }
        activeRigs.removeAll()
        for directory in ownedDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        ownedDirectories.removeAll()
        try await super.tearDown()
    }

    private static func hasDefaultAudioOutputRoute() -> Bool {
        if ProcessInfo.processInfo.environment["WILTED_REAL_AUDIO_FORCE_NO_ROUTE"] == "1" {
            return false
        }
        var outputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var deviceSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &outputAddress, 0, nil, &deviceSize, &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return false }

        var aliveAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &aliveAddress) else { return true }
        var alive: UInt32 = 0
        var aliveSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &aliveAddress, 0, nil, &aliveSize, &alive) == noErr else {
            return false
        }
        return alive != 0
    }

    private func requireRealAudioOutputRoute() throws {
        guard ProcessInfo.processInfo.environment["WILTED_REAL_AUDIO_TESTS"] == "1" else {
            throw XCTSkip("set WILTED_REAL_AUDIO_TESTS=1 to run real-audio EOF tests")
        }
        guard Self.hasDefaultAudioOutputRoute() else {
            throw XCTSkip("no audio output route")
        }
    }

    private func makeRig(
        episodeDurations: [Double],
        seedBase: Int = 1,
        delayRealEOFDelivery: Bool = false,
        name: String = #function
    ) async throws -> Rig {
        let directory = OwnedTestTemp.root
            .appendingPathComponent("wilted-real-audio-eof-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        ownedDirectories.append(directory)

        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        var revisions: [StoredAudioRevision] = []
        for (offset, seconds) in episodeDurations.enumerated() {
            let index = seedBase + offset
            let seed = String(String(repeating: String(index), count: 64).prefix(64))
            let itemID = try ItemID(rawValue: "item-" + seed)
            let wavURL = directory.appendingPathComponent("silent-\(index).wav")
            try AudiobookTestAudio.writeTone(
                to: wavURL, seconds: seconds, amplitude: 0, container: .wav
            )
            let byteCount = try Int64(Data(contentsOf: wavURL).count)
            let revision = try AudioRevision(
                itemID: itemID,
                revisionID: RevisionID(rawValue: "podcast-\(index)"),
                durationSeconds: seconds,
                byteCount: byteCount,
                contentHash: "sha256:" + seed,
                mediaType: "audio/wav",
                createdAt: Timestamp(Date()),
                schemaVersion: 1
            )
            try await store.saveReadyRevision(revision, mediaURL: wavURL)
            try await store.savePreparationOutcome(PodcastPreparationOutcome(
                episodeID: itemID,
                revisionID: revision.revisionID,
                policyDigest: "d",
                pipelineFingerprint: "f",
                semanticVersion: "v",
                producedAt: Timestamp(Date())
            ))
            revisions.append(StoredAudioRevision(revision: revision, mediaURL: wavURL))
        }

        let ids = revisions.map(\.revision.itemID)
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: ids,
            currentEpisodeID: ids.first
        ))

        let backend = AVAudioPlayerBackend()
        backend.volume = 0
        let delayedEOFBackend = delayRealEOFDelivery ? DelayedRealEOFBackend(decoder: backend) : nil
        let controllerBackend: any PlaybackBackend
        if let delayedEOFBackend {
            controllerBackend = delayedEOFBackend
        } else {
            controllerBackend = backend
        }
        let controller = PlaybackController(store: store, backend: controllerBackend)
        controller.setVolume(0)
        activeRigs.append((controller, backend))
        await controller.restorePodcastQueue()
        XCTAssertEqual(backend.volume, 0)
        return Rig(
            store: store,
            backend: backend,
            delayedEOFBackend: delayedEOFBackend,
            controller: controller,
            episodeIDs: ids,
            revisions: revisions,
            root: directory
        )
    }

    private func seekWhilePausedAndResume(
        _ controller: PlaybackController,
        backend: AVAudioPlayerBackend,
        to position: TimeInterval
    ) async throws {
        XCTAssertFalse(controller.isPlaying, "must start paused before seeking")
        XCTAssertFalse(backend.isPlaying, "backend must be paused before seeking")
        XCTAssertEqual(backend.trackedGenerationCount, 1, "loaded player must register one generation entry")
        try await controller.seek(to: position)
        XCTAssertFalse(controller.isPlaying, "seeking while paused must remain paused")
        XCTAssertFalse(backend.isPlaying, "backend must remain paused after seek")
        let outcome = try controller.start()
        XCTAssertEqual(outcome, .started, "resuming through the controller must start playback")
        XCTAssertTrue(controller.isPlaying, "AVAudioPlayerBackend.play() must return true")
        XCTAssertEqual(backend.volume, 0)
    }

    private func makeHeadline(_ id: String, at now: Date = Date()) throws -> Bulletin {
        try Bulletin(
            id: id,
            kind: .headline,
            text: "Headline \(id).",
            severity: .unknown,
            issuedAt: now,
            expiresAt: now.addingTimeInterval(3600)
        )
    }

    private func drainCompletionHandlers(_ controller: PlaybackController, timeoutSeconds: Int = 10) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeoutSeconds))
        while controller.completionHandlersInFlightForTesting > 0, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(
            controller.completionHandlersInFlightForTesting, 0,
            "completion handler remained in flight after \(timeoutSeconds) seconds"
        )
    }

    func testNaturalEOFCompletesOnceAdvancesAndStopsAtQueueEnd() async throws {
        try requireRealAudioOutputRoute()
        let rig = try await makeRig(episodeDurations: [0.5, 0.6], seedBase: 1)
        let ids = rig.episodeIDs
        var completions: [ItemID] = []
        var trackedCountsAtEOF: [ItemID: Int] = [:]
        var finishes = 0
        var advancedAnnounced = false
        let advancedToSecond = expectation(description: "first episode natural EOF advances to second")
        let stoppedAtQueueEnd = expectation(description: "second episode natural EOF stops at end of queue")

        rig.controller.podcastNaturalCompletionHandlerFactory = { [weak backend = rig.backend] itemID in
            trackedCountsAtEOF[itemID] = backend?.trackedGenerationCount
            return nil
        }
        rig.controller.podcastCompletionHandler = { itemID in
            completions.append(itemID)
        }
        rig.controller.podcastStateHandler = { itemID, fault in
            XCTAssertNil(fault)
            // The queue-end stop also reports the current item (ids[1]) here, so
            // fulfil only for the first report, never twice (XCTest raises on over-fulfil).
            if itemID == ids[1], !advancedAnnounced {
                advancedAnnounced = true
                advancedToSecond.fulfill()
            }
        }
        rig.controller.playbackDidFinishHandler = {
            finishes += 1
            stoppedAtQueueEnd.fulfill()
        }

        try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: 0.35)
        await fulfillment(of: [advancedToSecond], timeout: 10)
        try await rig.controller.pause()
        await drainCompletionHandlers(rig.controller)

        XCTAssertEqual(trackedCountsAtEOF[ids[0]], 0, "delegate EOF must prune the first player's generation")
        XCTAssertEqual(completions, [ids[0]], "first episode must record one completion before advancing")
        XCTAssertEqual(rig.controller.itemID, ids[1])
        XCTAssertEqual(finishes, 0, "advancing to a successor must not fire the stop handler")
        let firstPlayback = try await rig.store.playbackState(
            for: ids[0], revisionID: rig.revisions[0].revision.revisionID
        )
        XCTAssertEqual(firstPlayback?.completed, true)
        let firstListening = try await rig.store.listeningState(for: ids[0])
        XCTAssertNotNil(firstListening?.completedAt)

        try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: 0.45)
        await fulfillment(of: [stoppedAtQueueEnd], timeout: 10)
        await drainCompletionHandlers(rig.controller)

        XCTAssertEqual(trackedCountsAtEOF[ids[1]], 0, "delegate EOF must prune the final player's generation")
        XCTAssertEqual(rig.backend.trackedGenerationCount, 0, "no generation entry remains after queue end")
        XCTAssertEqual(completions, [ids[0], ids[1]], "each episode must complete exactly once")
        XCTAssertEqual(finishes, 1, "end of queue must fire playbackDidFinishHandler once")
        XCTAssertFalse(rig.controller.isPlaying)
        XCTAssertFalse(rig.backend.isPlaying)
    }

    func testHeadlineAtEndCompletesOnceWithoutReplaying() async throws {
        try requireRealAudioOutputRoute()
        // Check both just before the 0.1 s synthesized-EOF threshold (WAV resumes to delegate EOF)
        // and inside the final <= 0.1 s window (synthesized EOF), recording which path fired.
        for (passIndex, seekPosition) in [0.36, 0.44].enumerated() {
            let rig = try await makeRig(
                episodeDurations: [0.5, 0.6],
                seedBase: 10 + passIndex * 10
            )
            let ids = rig.episodeIDs
            let speaker = ImmediateBulletinSpeaker()
            let route = InterruptionRoute()
            let enabled = rig.controller.enableInterruptions(
                speaker: speaker,
                clock: PlaybackInterruptionClock(),
                routeSource: route
            )
            XCTAssertTrue(enabled)

            var completions: [ItemID] = []
            var trackedAtEOF: Int?
            var replayedFromStart = false
            let advanced = expectation(description: "headline at end advances once (seek=\(seekPosition))")

            speaker.onDidFinish = { [weak controller = rig.controller, weak backend = rig.backend] in
                guard let controller, let backend else { return }
                if controller.itemID == ids[0], backend.isPlaying, backend.currentTime < seekPosition - 0.05 {
                    replayedFromStart = true
                }
            }
            rig.controller.podcastNaturalCompletionHandlerFactory = { [weak backend = rig.backend] itemID in
                if itemID == ids[0] {
                    trackedAtEOF = backend?.trackedGenerationCount
                }
                return nil
            }
            rig.controller.podcastCompletionHandler = { itemID in
                completions.append(itemID)
            }
            rig.controller.podcastStateHandler = { itemID, fault in
                XCTAssertNil(fault)
                if itemID == ids[1] {
                    advanced.fulfill()
                }
            }

            try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: seekPosition)
            let headline = try makeHeadline("end-\(passIndex)")
            rig.controller.deliverBulletin(headline)
            XCTAssertTrue(rig.controller.adBreakReached())

            await fulfillment(of: [advanced], timeout: 10)
            try await rig.controller.pause()
            await drainCompletionHandlers(rig.controller)

            let observedTracked = try XCTUnwrap(trackedAtEOF)
            XCTAssertTrue(
                observedTracked == 0 || observedTracked == 1,
                "trackedGenerationCount must be 0 (delegate EOF) or 1 (synthesized <=0.1 s EOF)"
            )
            let eofPath = observedTracked == 0 ? "delegate" : "synthesized"
            XCTContext.runActivity(named: "seek=\(seekPosition)s EOF path=\(eofPath)") { _ in }
            FileHandle.standardError.write(Data("real-audio.observation headline-at-end seek=\(seekPosition) eof_path=\(eofPath) completions=\(completions.count)\n".utf8))
            XCTAssertFalse(replayedFromStart, "resuming after an end-of-episode headline must not replay from 0")
            XCTAssertEqual(speaker.spoken, [headline.text])
            XCTAssertEqual(completions, [ids[0]], "must record exactly one completion via \(eofPath) EOF path")
            XCTAssertEqual(rig.controller.itemID, ids[1])
            rig.controller.disableInterruptions(resuming: false)
            rig.backend.stop()
        }
    }

    func testMidEpisodeHeadlineGivesNoCompletionBeforeEOF() async throws {
        try requireRealAudioOutputRoute()
        let rig = try await makeRig(episodeDurations: [0.55], seedBase: 30)
        let episodeID = rig.episodeIDs[0]
        let speaker = ImmediateBulletinSpeaker()
        let route = InterruptionRoute()
        XCTAssertTrue(rig.controller.enableInterruptions(
            speaker: speaker,
            clock: PlaybackInterruptionClock(),
            routeSource: route
        ))

        var completions: [ItemID] = []
        var finishes = 0
        var trackedAtEOF: Int?
        let speechFinished = expectation(description: "mid-episode headline finished speaking and resumed")
        let reachedEOF = expectation(description: "episode reached natural EOF after mid-episode headline")

        rig.controller.podcastNaturalCompletionHandlerFactory = { [weak backend = rig.backend] _ in
            trackedAtEOF = backend?.trackedGenerationCount
            return nil
        }
        rig.controller.podcastCompletionHandler = { itemID in
            completions.append(itemID)
        }
        rig.controller.playbackDidFinishHandler = {
            finishes += 1
            reachedEOF.fulfill()
        }

        var completedBeforeEOF = false
        var completionsBeforeEOF = 0
        var finishesBeforeEOF = 0
        var trackedRightAfterHeadline = -1
        var playingRightAfterHeadline = false
        speaker.onDidFinish = { [weak controller = rig.controller, weak backend = rig.backend] in
            guard let controller, let backend else { return }
            completedBeforeEOF = controller.completed
            completionsBeforeEOF = completions.count
            finishesBeforeEOF = finishes
            trackedRightAfterHeadline = backend.trackedGenerationCount
            playingRightAfterHeadline = controller.isPlaying && backend.isPlaying
            speechFinished.fulfill()
        }

        try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: 0.15)
        let headline = try makeHeadline("mid-episode")
        rig.controller.deliverBulletin(headline)
        XCTAssertTrue(rig.controller.adBreakReached())
        XCTAssertTrue(completions.isEmpty, "holding for a mid-episode headline must not complete")

        await fulfillment(of: [speechFinished], timeout: 10)
        XCTAssertFalse(completedBeforeEOF, "mid-episode headline must not mark episode completed before EOF")
        XCTAssertEqual(completionsBeforeEOF, 0, "mid-episode headline must emit no completion before EOF")
        XCTAssertEqual(finishesBeforeEOF, 0, "mid-episode headline must not finish playback before EOF")
        XCTAssertEqual(trackedRightAfterHeadline, 1, "player generation stays tracked until real EOF")
        XCTAssertTrue(playingRightAfterHeadline, "program audio must resume after mid-episode headline")

        await fulfillment(of: [reachedEOF], timeout: 10)
        await drainCompletionHandlers(rig.controller)

        XCTAssertEqual(speaker.spoken, [headline.text])
        XCTAssertEqual(trackedAtEOF, 0, "delegate EOF must remove the player's generation entry")
        XCTAssertEqual(rig.backend.trackedGenerationCount, 0)
        XCTAssertEqual(completions, [episodeID], "natural EOF after headline must complete once")
        XCTAssertEqual(finishes, 1)
        XCTAssertTrue(rig.controller.completed)
    }

    func testInquiryRealRestartStopsSpeechAndCompletesRestartedRun() async throws {
        try requireRealAudioOutputRoute()
        let rig = try await makeRig(episodeDurations: [1.0], seedBase: 62)
        let speaker = try RealClipBulletinSpeaker(url: rig.revisions[0].mediaURL)
        defer { speaker.stop() }
        XCTAssertTrue(rig.controller.enableInterruptions(
            speaker: speaker,
            clock: PlaybackInterruptionClock(),
            routeSource: InterruptionRoute()
        ))

        try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: 0.15)
        rig.controller.deliverBulletin(try makeHeadline("restart"))
        XCTAssertTrue(rig.controller.adBreakReached())
        XCTAssertTrue(speaker.clip.isPlaying)
        XCTAssertFalse(rig.backend.isPlaying)

        let restartedRun = expectation(description: "the restarted run reaches its real EOF")
        var completionGeneration: UInt64?
        rig.controller.podcastCompletionHandler = { itemID in
            XCTAssertEqual(itemID, rig.episodeIDs[0])
            completionGeneration = rig.backend.loadedGeneration
            restartedRun.fulfill()
        }
        try await rig.controller.restart()
        let restartGeneration = rig.backend.loadedGeneration
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertFalse(speaker.clip.isPlaying, "narration must stop before restarted program audio")
        XCTAssertGreaterThan(speaker.stopCount, 0)

        await fulfillment(of: [restartedRun], timeout: 10)
        await drainCompletionHandlers(rig.controller)
        XCTAssertEqual(completionGeneration, restartGeneration,
                       "the new real run remains armed after Restart")
    }

    func testRealEOFWhileHeadlineSpeaksCompletesAfterTheBatch() async throws {
        try requireRealAudioOutputRoute()
        let rig = try await makeRig(
            episodeDurations: [2.0, 4.0], seedBase: 35, delayRealEOFDelivery: true)
        let ids = rig.episodeIDs
        let speaker = DeferredBulletinSpeaker()
        let route = InterruptionRoute()
        let delayedEOFBackend = try XCTUnwrap(rig.delayedEOFBackend)
        XCTAssertTrue(rig.controller.enableInterruptions(
            speaker: speaker, clock: PlaybackInterruptionClock(), routeSource: route))

        let realEOFDelivered = expectation(description: "the actual AVAudioPlayer delegate reached the adapter")
        delayedEOFBackend.onCapturedEOF = { realEOFDelivered.fulfill() }
        var completions: [ItemID] = []
        var trackedAtEOF: Int?
        var heldAtEOF = false
        var speakerOwnedAtEOF = false
        rig.controller.podcastNaturalCompletionHandlerFactory = { [weak controller = rig.controller, weak backend = rig.backend] _ in
            trackedAtEOF = backend?.trackedGenerationCount
            heldAtEOF = controller?.speechHeld == true
            speakerOwnedAtEOF = speaker.isSpeaking
            return nil
        }
        rig.controller.podcastCompletionHandler = { completions.append($0) }
        var advanced: XCTestExpectation?
        rig.controller.podcastStateHandler = { itemID, fault in
            XCTAssertNil(fault)
            if itemID == ids[1] { advanced?.fulfill() }
        }

        try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: 0.10)
        rig.controller.deliverBulletin(try makeHeadline("real-eof-held"))
        await fulfillment(of: [realEOFDelivered], timeout: 4)
        let bufferedEOF = try XCTUnwrap(delayedEOFBackend.capturedEOF)
        XCTAssertTrue(bufferedEOF.successfully)
        XCTAssertNotNil(bufferedEOF.runID, "the real delegate preserves its decoder run identity")
        XCTAssertEqual(rig.backend.trackedGenerationCount, 0,
                       "the actual AVAudioPlayer delegate pruned its live generation")
        XCTAssertTrue(rig.controller.isPlaying,
                      "the adapter holds logical playback until the captured delegate event is admitted")
        XCTAssertFalse(rig.backend.isPlaying, "the real decoder reached EOF before speech admission")

        XCTAssertTrue(rig.controller.adBreakReached())
        XCTAssertEqual(speaker.spoken.count, 1)
        XCTAssertTrue(speaker.isSpeaking, "the deferred speaker owns the hold until the test releases it")
        XCTAssertTrue(rig.controller.speechHeld)

        delayedEOFBackend.deliverCapturedEOF()
        XCTAssertEqual(trackedAtEOF, 0,
                       "the real decoder generation was pruned before controller admission")
        XCTAssertTrue(heldAtEOF, "controller admission happened only after speech claimed the hold")
        XCTAssertTrue(speakerOwnedAtEOF, "the headline was still owned at controller admission")
        XCTAssertEqual(rig.controller.itemID, ids[0])
        XCTAssertTrue(completions.isEmpty, "durable completion waits for the batch")
        XCTAssertEqual(rig.controller.deferredBackendCompletion?.isScheduled, false)

        advanced = expectation(description: "queue advances after speech finishes")
        speaker.finishSpeaking()
        await fulfillment(of: [try XCTUnwrap(advanced)], timeout: 2)
        await drainCompletionHandlers(rig.controller, timeoutSeconds: 1)
        XCTAssertEqual(completions, [ids[0]], "the queued successor starts after exactly one completion")
        XCTAssertEqual(rig.controller.itemID, ids[1])
    }

    func testPauseBetweenEOFAndCompletionTaskRecordsCompletionAndHoldsAdvance() async throws {
        try requireRealAudioOutputRoute()
        let rig = try await makeRig(episodeDurations: [0.5, 0.5], seedBase: 40)
        let ids = rig.episodeIDs
        var completions: [ItemID] = []
        var observed: [ItemID?] = []
        var finishes = 0
        var trackedAtEOF: Int?
        var pausedInGap = false
        let completionRecorded = expectation(description: "durable completion recorded for finished episode")

        rig.controller.podcastNaturalCompletionHandlerFactory = {
            [weak controller = rig.controller, weak backend = rig.backend] itemID in
            if itemID == ids[0] {
                trackedAtEOF = backend?.trackedGenerationCount
                do {
                    try controller?.pauseAudio()
                    pausedInGap = true
                } catch {
                    XCTFail("pauseAudio in EOF gap failed: \(error)")
                }
            }
            return nil
        }
        rig.controller.podcastCompletionHandler = { itemID in
            completions.append(itemID)
            if itemID == ids[0] {
                completionRecorded.fulfill()
            }
        }
        rig.controller.podcastStateHandler = { itemID, _ in
            observed.append(itemID)
        }
        rig.controller.playbackDidFinishHandler = {
            finishes += 1
        }

        try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: 0.35)
        await fulfillment(of: [completionRecorded], timeout: 10)
        await drainCompletionHandlers(rig.controller)

        XCTAssertTrue(pausedInGap)
        XCTAssertEqual(trackedAtEOF, 0, "delegate EOF must drop trackedGenerationCount before pause holds advance")
        XCTAssertEqual(rig.backend.trackedGenerationCount, 0, "held advance must not load a successor player")
        XCTAssertEqual(completions, [ids[0]], "finished episode still records one durable completion")
        XCTAssertEqual(rig.controller.itemID, ids[0], "W-INV-018: next episode must not be loaded")
        XCTAssertFalse(rig.controller.isPlaying)
        XCTAssertFalse(rig.backend.isPlaying)
        XCTAssertTrue(observed.isEmpty, "W-INV-018: nothing is announced when advance is cancelled by pause")
        XCTAssertEqual(finishes, 0, "W-INV-018: cancelled advance does not announce stop")

        let queue = try await rig.store.podcastQueueState()
        XCTAssertEqual(queue.currentEpisodeID, ids[0], "W-INV-018: stored queue still names finished episode")
        let listening = try await rig.store.listeningState(for: ids[0])
        XCTAssertNotNil(listening?.completedAt)
    }

    func testNewerPlayCommandGivesNoStaleAdvance() async throws {
        try requireRealAudioOutputRoute()
        let rig = try await makeRig(episodeDurations: [0.5, 0.5, 0.8], seedBase: 50)
        let ids = rig.episodeIDs
        var completions: [ItemID] = []
        var observed: [ItemID?] = []
        var finishes = 0
        var trackedAtFirstEOF: Int?
        var issuedNewerPlay = false
        let thirdStarted = expectation(description: "newer play command loads and starts third episode")

        rig.controller.podcastNaturalCompletionHandlerFactory = { [weak backend = rig.backend] itemID in
            if itemID == ids[0] {
                trackedAtFirstEOF = backend?.trackedGenerationCount
            }
            return nil
        }
        rig.controller.podcastCompletionHandler = { itemID in
            completions.append(itemID)
        }
        rig.controller.podcastStateHandler = { itemID, fault in
            XCTAssertNil(fault)
            observed.append(itemID)
            if itemID == ids[2] {
                thirdStarted.fulfill()
            }
        }
        rig.controller.playbackDidFinishHandler = {
            finishes += 1
        }
        rig.controller.episodeEligibilityPredicate = { [unowned controller = rig.controller] candidateID in
            if candidateID == ids[1], !issuedNewerPlay {
                issuedNewerPlay = true
                do {
                    try await controller.playPodcastQueueEpisodeNow(ids[2])
                } catch {
                    XCTFail("newer play command failed: \(error)")
                }
            }
            return true
        }

        try await seekWhilePausedAndResume(rig.controller, backend: rig.backend, to: 0.35)
        await fulfillment(of: [thirdStarted], timeout: 10)
        await drainCompletionHandlers(rig.controller)

        XCTAssertTrue(issuedNewerPlay)
        XCTAssertEqual(trackedAtFirstEOF, 0, "delegate EOF must prune the first episode's generation entry")
        XCTAssertEqual(completions, [ids[0]], "first episode records one completion")
        XCTAssertEqual(rig.controller.itemID, ids[2], "newer play command must win without stale advance to ids[1]")
        XCTAssertTrue(rig.controller.isPlaying, "newer play command leaves the third episode playing")
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.trackedGenerationCount, 1, "active third player tracks one generation")
        XCTAssertEqual(observed, [ids[2]], "stale advance to ids[1] must never be announced")
        XCTAssertEqual(finishes, 0, "stale completion must not stop the newly started episode")

        let queue = try await rig.store.podcastQueueState()
        XCTAssertEqual(queue.currentEpisodeID, ids[2])
        try await rig.controller.pause()
    }
}
