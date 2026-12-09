import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

/// Holds a decoder-produced EOF until the test admits it to the controller.
/// This models AVAudioPlayer's callback snapshot before its main-actor hop.
@MainActor
private final class CapturedRunPlaybackBackend: PlaybackRunAwareBackend {
    var duration: TimeInterval = 42
    var currentTime: TimeInterval = 0
    var isPlaying = false
    var rate: Float = 1
    var volume: Float = 1
    private(set) var loadedGeneration: UInt64 = 0
    private(set) var armedRunID: UInt64?
    private(set) var loadCount = 0
    var completionHandler: (@MainActor @Sendable (UInt64, Bool) -> Void)?
    var runCompletionHandler: (@MainActor @Sendable (UInt64, UInt64?, Bool) -> Void)?

    func load(url: URL) throws {
        loadedGeneration &+= 1
        loadCount += 1
        currentTime = 0
        isPlaying = false
    }

    @discardableResult func play() -> Bool { isPlaying = true; return true }
    func pause() { isPlaying = false }
    func stop() { isPlaying = false }
    func setPlaybackRunID(_ runID: UInt64?) { armedRunID = runID }

    func captureSuccessfulEOF() -> @MainActor @Sendable () -> Void {
        isPlaying = false
        currentTime = duration
        let generation = loadedGeneration
        let runID = armedRunID
        return { [weak self] in self?.runCompletionHandler?(generation, runID, true) }
    }

    func finishSuccessfully() {
        let generation = loadedGeneration
        let runID = armedRunID
        isPlaying = false
        currentTime = duration
        runCompletionHandler?(generation, runID, true)
    }
}

@MainActor
private struct EOFQueueRig {
    let root: URL
    let store: LocalLibraryStore
    let revisions: [StoredAudioRevision]
    let backend: CapturedRunPlaybackBackend
    let controller: PlaybackController
}

@MainActor
extension PlaybackControllerTests {
    private func eofQueueRig(name: String = #function) async throws -> EOFQueueRig {
        let path = storeURL(name)
        let root = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: path)
        let first = try await queueRevision(index: 3, root: root, store: store)
        let second = try await queueRevision(index: 4, root: root, store: store)
        let revisions = [first, second]
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: revisions.map(\.revision.itemID),
            currentEpisodeID: revisions[0].revision.itemID
        ))
        let backend = CapturedRunPlaybackBackend()
        let controller = PlaybackController(store: store, backend: backend)
        await controller.restorePodcastQueue()
        return EOFQueueRig(root: root, store: store, revisions: revisions,
                           backend: backend, controller: controller)
    }

    func testPauseAfterDecoderEOFBeforeAdmissionCompletesWithoutAdvancing() async throws {
        let rig = try await eofQueueRig()
        defer { rig.backend.stop(); try? FileManager.default.removeItem(at: rig.root) }
        let first = rig.revisions[0].revision
        let second = rig.revisions[1].revision
        var completions: [ItemID] = []
        var observations: [ItemID?] = []
        rig.controller.podcastCompletionHandler = { completions.append($0) }
        rig.controller.podcastStateHandler = { itemID, fault in
            XCTAssertNil(fault)
            observations.append(itemID)
        }

        try rig.controller.play()
        let deliverCapturedEOF = rig.backend.captureSuccessfulEOF()
        try rig.controller.pauseAudio()
        deliverCapturedEOF()
        await waitUntil {
            rig.controller.completionHandlersInFlightForTesting == 0 && completions.count == 1
        }

        XCTAssertEqual(completions, [first.itemID], "EOF remains owned by the run that reached the decoder end")
        XCTAssertEqual(rig.controller.itemID, first.itemID)
        XCTAssertFalse(rig.controller.isPlaying)
        XCTAssertFalse(rig.backend.isPlaying)
        XCTAssertTrue(observations.isEmpty, "Pause holds the successor announcement")
        let queue = try await rig.store.podcastQueueState()
        XCTAssertEqual(queue.currentEpisodeID, first.itemID)
        XCTAssertNotEqual(queue.currentEpisodeID, second.itemID)
        let saved = try await rig.store.playbackState(for: first.itemID, revisionID: first.revisionID)
        XCTAssertEqual(saved?.completed, true)
    }

    func testRestartCancelsHeldOldEOFAndArmsTheRestartedDecoderRun() async throws {
        let rig = try await eofQueueRig()
        defer {
            rig.controller.disableInterruptions(resuming: false)
            rig.backend.stop()
            try? FileManager.default.removeItem(at: rig.root)
        }
        let first = rig.revisions[0].revision.itemID
        let second = rig.revisions[1].revision.itemID
        let speaker = StubSpeaker()
        let wall = TestWallClock()
        XCTAssertTrue(rig.controller.enableInterruptions(
            speaker: speaker, clock: wall.clock, routeSource: InterruptionRoute()))
        var completions: [ItemID] = []
        var observations: [ItemID?] = []
        rig.controller.podcastCompletionHandler = { completions.append($0) }
        rig.controller.podcastStateHandler = { itemID, fault in
            XCTAssertNil(fault)
            observations.append(itemID)
        }

        try rig.controller.play()
        rig.controller.deliverBulletin(try bulletin("restart-held-eof", .headline, .unknown, at: wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())
        let oldRunID = rig.backend.armedRunID
        rig.backend.finishSuccessfully()
        XCTAssertTrue(rig.controller.speechHeld)
        XCTAssertNotNil(rig.controller.deferredBackendCompletion)
        speaker.reentrantStop = true

        try await rig.controller.restart()

        XCTAssertNil(rig.controller.deferredBackendCompletion, "Restart supersedes the held EOF")
        XCTAssertEqual(rig.controller.itemID, first)
        XCTAssertEqual(rig.backend.currentTime, 0)
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertNil(rig.controller.speakingBulletin)
        XCTAssertNotEqual(rig.backend.armedRunID, oldRunID, "Restart arms a fresh decoder run")
        XCTAssertTrue(completions.isEmpty, "the superseded old EOF is not written as completion")

        rig.backend.finishSuccessfully()
        await waitUntil { completions == [first] && rig.controller.itemID == second }
        XCTAssertEqual(completions, [first], "the restarted run completes once")
        XCTAssertEqual(observations, [second], "only the new run advances the queue")
        XCTAssertTrue(rig.backend.isPlaying)
    }

    func testPlayDuringScheduledEOFHandoffLeavesAcceptedCompletionInCharge() async throws {
        let rig = try await eofQueueRig()
        defer {
            rig.controller.disableInterruptions(resuming: false)
            rig.backend.stop()
            try? FileManager.default.removeItem(at: rig.root)
        }
        let first = rig.revisions[0].revision.itemID
        let second = rig.revisions[1].revision.itemID
        let speaker = StubSpeaker()
        let wall = TestWallClock()
        XCTAssertTrue(rig.controller.enableInterruptions(
            speaker: speaker, clock: wall.clock, routeSource: InterruptionRoute()))
        var completions: [ItemID] = []
        rig.controller.podcastCompletionHandler = { completions.append($0) }

        try rig.controller.play()
        rig.controller.deliverBulletin(try bulletin("play-held-eof", .headline, .unknown, at: wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())
        rig.backend.finishSuccessfully()
        XCTAssertTrue(rig.controller.speechHeld)
        speaker.finishSpeaking()
        XCTAssertEqual(rig.controller.deferredBackendCompletion?.isScheduled, true)
        let generation = rig.backend.loadedGeneration

        XCTAssertEqual(try rig.controller.start(), .completionPending)
        XCTAssertEqual(rig.backend.loadedGeneration, generation, "Play cannot replace a scheduled EOF decoder")
        await waitUntil {
            completions == [first] && rig.controller.itemID == second
                && rig.controller.completionHandlersInFlightForTesting == 0
        }

        XCTAssertEqual(completions, [first])
        XCTAssertEqual(rig.controller.itemID, second)
        XCTAssertTrue(rig.backend.isPlaying)
    }
}
