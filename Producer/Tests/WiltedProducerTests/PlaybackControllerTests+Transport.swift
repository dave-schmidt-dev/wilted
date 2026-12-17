import Foundation
import XCTest
import WiltedDomain
@testable import WiltedProducer

private struct PlaybackCheckpointGateFailure: Error {}

/// Transport, start and route-recovery coverage for `PlaybackController`:
/// resume on load, play/pause, seeking, rewind and restart sessions, retry
/// after a backend failure, and rebuilding after an audio route change.
/// Shared fixtures (`FakeBackend`, `storeURL`, `fixture`, `queueRevision`,
/// `waitUntil`) live in `PlaybackControllerTests.swift`.
@MainActor
extension PlaybackControllerTests {
    func testPauseThenNewControllerResumesMatchingRevision() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try await storedFixture(in: store)
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend, deviceID: "test-device")
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        backend.currentTime = 12
        try controller.play()
        try await controller.pause()

        let resumed = PlaybackController(store: store, backend: FakeBackend(), deviceID: "test-device")
        try await resumed.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        XCTAssertEqual(resumed.positionSeconds, 12)
        XCTAssertEqual(resumed.revisionID, revision.revisionID)
    }

    func testMismatchedRevisionResumeIsIgnored() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (article, first) = try fixture()
        let second = try AudioRevision(itemID: article.itemID, revisionID: RevisionID(rawValue: "revision-two"),
                                       durationSeconds: 42, byteCount: 1,
                                       contentHash: "sha256:\(String(repeating: "b", count: 64))",
                                       mediaType: "audio/mp4", createdAt: Timestamp(Date()), schemaVersion: 1)
        let state = try PlaybackState(itemID: article.itemID, revisionID: first.revisionID, sessionID: "old-session",
                                      sequence: 3, positionSeconds: 30, durationSeconds: 42, completed: false,
                                      intent: .progress, deviceID: "test-device", updatedAt: Timestamp(Date()))
        try await store.save(playback: state)
        let controller = PlaybackController(store: store, backend: FakeBackend())
        try await controller.load(revision: second, mediaURL: URL(fileURLWithPath: "/tmp/other.m4a"))
        XCTAssertEqual(controller.positionSeconds, 0)
        XCTAssertNotEqual(controller.sessionID, state.sessionID)
    }

    func testRouteRecoveryPreservesPositionAndPlayState() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        backend.currentTime = 17
        try controller.play()
        try await controller.recoverFromRouteChange()
        XCTAssertEqual(backend.currentTime, 17)
        XCTAssertTrue(backend.isPlaying)
        XCTAssertEqual(backend.loadCount, 2)
    }

    func testRewindAndRestartCreateNewSessionsAndExplicitIntent() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        let initialSession = try XCTUnwrap(controller.sessionID)
        backend.currentTime = 20
        try await controller.checkpoint()
        try await controller.seekBackward(seconds: 5)
        let rewindSession = try XCTUnwrap(controller.sessionID)
        XCTAssertNotEqual(rewindSession, initialSession)
        XCTAssertEqual(controller.intent, .rewind)
        XCTAssertEqual(controller.positionSeconds, 15)
        try await controller.restart()
        XCTAssertNotEqual(controller.sessionID, rewindSession)
        XCTAssertEqual(controller.intent, .restart)
        XCTAssertEqual(controller.positionSeconds, 0)
        XCTAssertFalse(backend.isPlaying, "Restart preserves the paused state")
    }

    func testRewindRefusalReportsFailureAndKeepsTargetForRetry() async throws {
        let path = storeURL()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try await storedFixture(in: store)
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        try controller.play()
        backend.currentTime = 22
        backend.refusesPlay = true

        do {
            try await controller.rewind(seconds: 10)
            XCTFail("rewind reported success despite a refused restart")
        } catch {
            XCTAssertEqual(error as? PlaybackTransportError, .backendRefused(revision.itemID))
        }
        XCTAssertEqual(controller.livePositionSeconds, 12)
        XCTAssertEqual(backend.currentTime, 12)
        XCTAssertFalse(backend.isPlaying)
        let saved = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        XCTAssertEqual(saved?.positionSeconds, 12, "the failed restart must not lose the rewind target")
    }

    func testTypedReloadFailureSurvivesFailedRescueCheckpoint() async throws {
        for routeUnavailable in [false, true] {
            let path = storeURL()
            defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
            let store = try LocalLibraryStore(url: path)
            let (_, revision) = try await storedFixture(in: store)
            let backend = RefusingBackend()
            let controller = PlaybackController(store: store, backend: backend)
            let route = InterruptionRoute()
            controller.enableOutputLossPause(source: route)
            try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
            backend.currentTime = 20
            try controller.play()
            try await controller.checkpoint()
            backend.failsLoad = true
            if routeUnavailable { route.route = nil }
            controller.checkpointWriteGateForTesting = { throw PlaybackCheckpointGateFailure() }

            do {
                try await controller.seek(to: 5)
                XCTFail("the backend rebuild failure must propagate")
            } catch let error as PlaybackTransportError {
                XCTAssertEqual(error, routeUnavailable
                    ? .routeUnavailable(revision.itemID) : .decodeFailed(revision.itemID))
            }

            XCTAssertEqual(controller.livePositionSeconds, 5, "the retry target remains in memory")
            let saved = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
            XCTAssertEqual(saved?.positionSeconds, 20, "a failed rescue write leaves the prior durable checkpoint")
        }
    }

    func testBackendRefusalSurvivesFailedRescueCheckpoint() async throws {
        let path = storeURL()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try await storedFixture(in: store)
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        backend.currentTime = 22
        try controller.play()
        try await controller.checkpoint()
        backend.refusesPlay = true
        controller.checkpointWriteGateForTesting = { throw PlaybackCheckpointGateFailure() }

        do {
            try await controller.restart()
            XCTFail("the backend refusal must propagate")
        } catch let error as PlaybackTransportError {
            XCTAssertEqual(error, .backendRefused(revision.itemID))
        }

        XCTAssertEqual(controller.livePositionSeconds, 0, "the restart target remains in memory")
        let saved = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        XCTAssertEqual(saved?.positionSeconds, 22, "a failed rescue write leaves the prior durable checkpoint")
    }

    func testRouteRecoveryRefusalReportsFailureAndKeepsPosition() async throws {
        let path = storeURL()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        try controller.play()
        backend.currentTime = 22
        backend.refusesPlay = true

        do {
            try await controller.recoverFromRouteChange()
            XCTFail("route recovery reported success despite a refused restart")
        } catch {
            XCTAssertEqual(error as? PlaybackTransportError, .backendRefused(revision.itemID))
        }
        XCTAssertEqual(controller.livePositionSeconds, 22)
        XCTAssertEqual(backend.currentTime, 22)
        XCTAssertFalse(controller.isPlaying)
    }

    func testArticleFailureAtEndStaysIncompleteAndPlayRetryRearmsCompletion() async throws {
        let path = storeURL()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try await storedFixture(in: store)
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend)
        var finishCount = 0
        var podcastObservationCount = 0
        controller.playbackDidFinishHandler = { finishCount += 1 }
        controller.podcastStateHandler = { _, _ in podcastObservationCount += 1 }
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/fake.m4a"))
        try controller.play()
        let failedGeneration = backend.loadedGeneration
        backend.currentTime = backend.duration
        backend.finish(successfully: false)
        await waitUntil { finishCount == 1 }
        try await controller.checkpoint()
        let failedState = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        XCTAssertEqual(try XCTUnwrap(failedState).positionSeconds, backend.duration)
        XCTAssertFalse(try XCTUnwrap(failedState).completed)
        XCTAssertFalse(controller.completed)
        XCTAssertEqual(podcastObservationCount, 0, "an article failure must preserve the UI's article identity")

        backend.currentTime = 0
        try controller.play()
        XCTAssertNotEqual(backend.loadedGeneration, failedGeneration)
        XCTAssertNil(controller.recoverableFault)
        XCTAssertEqual(backend.currentTime, backend.duration,
                       "retry must restore the stop checkpoint even if the failed player reset")
        backend.finish(generation: failedGeneration, successfully: true)
        await drainCompletionHandlers(controller)
        XCTAssertTrue(controller.isPlaying)
        XCTAssertEqual(finishCount, 1)

        backend.finish(successfully: true)
        await waitUntil { finishCount == 2 }
        backend.finish(successfully: false)
        backend.finish(successfully: true)
        await drainCompletionHandlers(controller)
        XCTAssertTrue(controller.completed)
        XCTAssertNil(controller.recoverableFault, "failure after success is a contradictory duplicate")
        XCTAssertEqual(finishCount, 2)
        XCTAssertEqual(podcastObservationCount, 0)
    }

    func testFailureWithResetBackendRetainsCheckpointForRetry() async throws {
        let path = storeURL()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try await storedFixture(in: store)
        let backend = FakeBackend()
        backend.resetsTimeOnFailure = true
        let controller = PlaybackController(store: store, backend: backend)
        var finishCount = 0
        controller.playbackDidFinishHandler = { finishCount += 1 }
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/fake.m4a"))
        try controller.play()
        backend.currentTime = 19
        try await controller.checkpoint()
        backend.currentTime = 25
        backend.finish(successfully: false)
        await waitUntil { finishCount == 1 }
        XCTAssertEqual(backend.currentTime, 0, "the fake resets before delivering the failure callback")
        XCTAssertEqual(controller.livePositionSeconds, 19,
                       "the readout must retain progress when the failed backend clock resets")
        try await controller.checkpoint()
        XCTAssertEqual(controller.livePositionSeconds, 19)
        let saved = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        XCTAssertEqual(try XCTUnwrap(saved).positionSeconds, 19)
        XCTAssertFalse(try XCTUnwrap(saved).completed)
        try controller.play()
        XCTAssertEqual(backend.currentTime, 19)
        XCTAssertEqual(controller.positionSeconds, 19)

        backend.finish(successfully: false)
        await waitUntil { finishCount == 2 }
        XCTAssertEqual(backend.currentTime, 0)
        try await controller.recoverFromRouteChange()
        XCTAssertEqual(backend.currentTime, 19, "route recovery must also retain the stop checkpoint")
        XCTAssertEqual(controller.livePositionSeconds, 19)
        XCTAssertNil(controller.recoverableFault)
    }

    func testRewindAndRestartClearFailureWithoutAnotherPlayReload() async throws {
        let path = storeURL()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try await storedFixture(in: store)
        let backend = FakeBackend()
        backend.resetsTimeOnFailure = true
        let controller = PlaybackController(store: store, backend: backend)
        var finishCount = 0
        controller.playbackDidFinishHandler = { finishCount += 1 }
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/fake.m4a"))
        try controller.play()
        backend.currentTime = 20
        try await controller.checkpoint()
        let interruptedSession = controller.sessionID
        backend.finish(successfully: false)
        await waitUntil { finishCount == 1 }
        XCTAssertEqual(backend.currentTime, 0)
        XCTAssertEqual(controller.livePositionSeconds, 20)

        try await controller.seekBackward(seconds: 5)
        XCTAssertEqual(controller.positionSeconds, 15)
        XCTAssertEqual(controller.intent, .rewind)
        XCTAssertNotEqual(controller.sessionID, interruptedSession)
        XCTAssertNil(controller.recoverableFault)
        XCTAssertEqual(backend.loadCount, 2)
        try controller.play()
        XCTAssertEqual(backend.loadCount, 2, "rewind already restored a valid backend generation")
        XCTAssertEqual(backend.currentTime, 15)
        backend.currentTime = 18
        try await controller.checkpoint()
        let rewoundState = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        let rewoundCheckpoint = try XCTUnwrap(rewoundState)
        XCTAssertEqual(rewoundCheckpoint.intent, .rewind, "durable checkpoints retain the explicit session intent")

        backend.finish(successfully: false)
        await waitUntil { finishCount == 2 }
        try await controller.restart()
        XCTAssertNil(controller.recoverableFault)
        XCTAssertEqual(backend.loadCount, 3)
        try controller.play()
        XCTAssertEqual(backend.loadCount, 3, "restart already restored a valid backend generation")
        XCTAssertEqual(backend.currentTime, 0)
        backend.currentTime = 3
        try await controller.checkpoint()
        let restartedState = try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        let restartedCheckpoint = try XCTUnwrap(restartedState)
        XCTAssertEqual(restartedCheckpoint.intent, .restart, "durable checkpoints retain the explicit session intent")
    }

    func testSelectingPodcastWithAutoplayStartsBackend() async throws {
        let path = storeURL(); let root = path.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: path)
        let episode = try await queueRevision(index: 7, root: root, store: store)
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: [episode.revision.itemID], currentEpisodeID: nil
        ))
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend)

        try await controller.selectPodcastQueueEpisode(episode.revision.itemID, autoplay: true)

        XCTAssertTrue(backend.isPlaying)
        XCTAssertTrue(controller.isPlaying)
        let queueState = try await store.podcastQueueState()
        XCTAssertEqual(queueState.currentEpisodeID, episode.revision.itemID)
    }

    func testDirectSeekClampsUsesLivePositionAndFencesOldRunCompletion() async throws {
        let path = storeURL(); let root = path.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: path)
        let first = try await queueRevision(index: 3, root: root, store: store)
        let second = try await queueRevision(index: 4, root: root, store: store)
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: [first.revision.itemID, second.revision.itemID],
            currentEpisodeID: first.revision.itemID
        ))
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend)
        await controller.restorePodcastQueue()
        backend.currentTime = 10

        try await controller.seekForward(seconds: 30)
        XCTAssertEqual(controller.positionSeconds, 40, "relative seeks must use the live engine position")
        let oldGeneration = backend.loadedGeneration
        let oldSession = controller.sessionID
        try await controller.seek(to: -100)
        XCTAssertEqual(controller.positionSeconds, 0)
        XCTAssertNotEqual(controller.sessionID, oldSession)
        XCTAssertGreaterThan(backend.loadedGeneration, oldGeneration)

        backend.finish(generation: oldGeneration, successfully: true)
        await drainCompletionHandlers(controller)
        XCTAssertEqual(controller.itemID, first.revision.itemID)
        XCTAssertFalse(controller.completed)

        try await controller.seek(to: 500)
        XCTAssertEqual(controller.positionSeconds, 42)
        await XCTAssertThrowsErrorAsync(try await controller.seek(to: .nan)) { error in
            guard case .invalidSeek = error as? PlaybackControllerError else {
                return XCTFail("expected invalid seek, got \(error)")
            }
        }
    }

    // W-INV-040: the Mac moves the audio at once and writes the checkpoint
    // behind the person's next action, so a non-checkpointing seek moves the
    // playhead (forward or back, with a new session) and writes nothing.
    func testSeekWithoutCheckpointingMovesThePlayheadAndLeavesTheWriteToTheCaller() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try await storedFixture(in: store)
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend, deviceID: "test-device")
        try await controller.load(revision: revision, mediaURL: path.deletingLastPathComponent().appendingPathComponent("audio.m4a"))
        func stored() async throws -> PlaybackState? {
            try await store.playbackState(for: revision.itemID, revisionID: revision.revisionID)
        }
        backend.currentTime = 10

        try await controller.seek(to: 30, checkpointing: false)
        XCTAssertEqual(backend.currentTime, 30)
        XCTAssertEqual(controller.positionSeconds, 30)
        let unwrittenForward = try await stored()
        XCTAssertNil(unwrittenForward, "a forward move makes no store write")

        let session = controller.sessionID
        try await controller.seek(to: 5, checkpointing: false)
        XCTAssertEqual(controller.positionSeconds, 5)
        XCTAssertNotEqual(controller.sessionID, session, "a backward move still starts a new session")
        let unwrittenBackward = try await stored()
        XCTAssertNil(unwrittenBackward, "a backward move makes no store write")

        try await controller.checkpoint()
        let written = try await stored()
        XCTAssertEqual(written?.positionSeconds, 5)
        XCTAssertEqual(written?.sessionID, controller.sessionID)
    }

    func testDefaultForwardSeekAdvancesThirtySeconds() async throws {
        let path = storeURL()
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let backend = FakeBackend()
        let controller = PlaybackController(store: try LocalLibraryStore(url: path), backend: backend)
        let (_, revision) = try fixture()
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        backend.currentTime = 5

        try await controller.seekForward()

        XCTAssertEqual(controller.positionSeconds, 35)
    }

    func testExplicitRestartAllowsSecondExactlyOnceCompletionAndRejectsOldCallbacks() async throws {
        let path = storeURL(); let root = path.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: path)
        let first = try await queueRevision(index: 5, root: root, store: store)
        let second = try await queueRevision(index: 6, root: root, store: store)
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: [first.revision.itemID], currentEpisodeID: first.revision.itemID
        ))
        let backend = FakeBackend()
        let controller = PlaybackController(store: store, backend: backend)
        await controller.restorePodcastQueue()

        let firstRunGeneration = backend.loadedGeneration
        backend.finish(successfully: true)
        await waitUntil { controller.completed }
        XCTAssertEqual(controller.itemID, first.revision.itemID)

        try await controller.restart()
        let restartedGeneration = backend.loadedGeneration
        XCTAssertGreaterThan(restartedGeneration, firstRunGeneration)
        XCTAssertFalse(controller.completed)
        XCTAssertEqual(controller.positionSeconds, 0)
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: [first.revision.itemID, second.revision.itemID],
            currentEpisodeID: first.revision.itemID
        ))

        backend.finish(generation: firstRunGeneration, successfully: true)
        await drainCompletionHandlers(controller)
        XCTAssertEqual(controller.itemID, first.revision.itemID)

        backend.finish(generation: restartedGeneration, successfully: true)
        backend.finish(generation: restartedGeneration, successfully: true)
        await waitUntil { controller.itemID == second.revision.itemID }
        // Loading the successor precedes the durable queue update. Keep the store alive through both.
        await drainCompletionHandlers(controller)
        let committedQueue = try await store.podcastQueueState()
        XCTAssertEqual(committedQueue.currentEpisodeID, second.revision.itemID)
        XCTAssertEqual(controller.itemID, second.revision.itemID)
        XCTAssertEqual(backend.loadCount, 3, "the restarted run may advance only once")
    }

    func testBackendRefusalIsTypedAndKeepsPlayheadWithoutRouteFault() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        backend.currentTime = 9
        backend.refusesPlay = true

        await XCTAssertThrowsErrorAsync(_ = try controller.start()) { error in
            XCTAssertEqual(error as? PlaybackTransportError, .backendRefused(revision.itemID))
        }
        await XCTAssertThrowsErrorAsync(try await controller.toggle()) { error in
            XCTAssertEqual(error as? PlaybackTransportError, .backendRefused(revision.itemID))
        }
        XCTAssertFalse(controller.isPlaying, "a refused start must never be reported as playing")
        XCTAssertEqual(backend.currentTime, 9)
        XCTAssertNil(controller.recoverableFault, "a refusal is not an engine or route fault")
        XCTAssertEqual(backend.loadCount, 1, "a refusal must not rebuild the backend")

        backend.refusesPlay = false
        XCTAssertEqual(try controller.start(), .started)
        XCTAssertTrue(controller.isPlaying)
    }

    func testStartReportsAlreadyPlayingWithoutAskingBackendAgain() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        await XCTAssertThrowsErrorAsync(_ = try controller.start()) { error in
            XCTAssertEqual(error as? PlaybackControllerError, .noLoadedRevision)
        }
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        XCTAssertEqual(try controller.start(), .started)
        XCTAssertEqual(try controller.start(), .alreadyPlaying)
        XCTAssertEqual(backend.playCount, 1)
        try await controller.toggle()
        XCTAssertFalse(controller.isPlaying, "toggle while playing pauses and never reports refusal")
        XCTAssertEqual(backend.playCount, 1)
    }

    /// Play Now whose start gate declines moves the queue and loads, but only
    /// an explicit `start()` asks the backend to play.
    func testPlayNowDeclinedByStartGateMovesQueueAndNeverStarts() async throws {
        let path = storeURL(); let root = path.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: path)
        let first = try await queueRevision(index: 21, root: root, store: store)
        let second = try await queueRevision(index: 22, root: root, store: store)
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: [first.revision.itemID], currentEpisodeID: first.revision.itemID
        ))
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        await controller.restorePodcastQueue()

        try await controller.playPodcastQueueEpisodeNow(second.revision.itemID, startsIf: { false })
        XCTAssertEqual(controller.itemID, second.revision.itemID)
        let state = try await store.podcastQueueState()
        XCTAssertEqual(state.currentEpisodeID, second.revision.itemID)
        XCTAssertEqual(backend.playCount, 0, "nothing starts without the caller's start()")
        XCTAssertFalse(controller.isPlaying)

        try await controller.playPodcastQueueEpisodeNow(second.revision.itemID, startsIf: { false })
        XCTAssertEqual(backend.playCount, 0, "re-selecting the loaded current episode does not start it either")
        XCTAssertEqual(try controller.start(), .started)
        XCTAssertEqual(backend.playCount, 1)
    }

    func testBackendRebuildFailuresAreTypedRouteFaults() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        let mediaURL = URL(fileURLWithPath: "/tmp/audio.m4a")
        let route = InterruptionRoute()
        controller.enableOutputLossPause(source: route)
        try await controller.load(revision: revision, mediaURL: mediaURL)
        try controller.play()
        backend.currentTime = 20
        route.route = nil
        backend.failsLoad = true

        await XCTAssertThrowsErrorAsync(try await controller.recoverFromRouteChange()) { error in
            XCTAssertEqual(error as? PlaybackTransportError, .routeUnavailable(revision.itemID))
        }
        await XCTAssertThrowsErrorAsync(try await controller.restart()) { error in
            XCTAssertEqual(error as? PlaybackTransportError, .routeUnavailable(revision.itemID))
        }
        backend.failsLoad = false
        route.route = MacAudioRoute(device: 10, source: 1, jackConnected: true)
        try await controller.load(revision: revision, mediaURL: mediaURL)
        try controller.play()
        backend.finish(successfully: false)
        await waitUntil { controller.recoverableFault == .playbackFailed(revision.itemID) }
        backend.failsLoad = true
        await XCTAssertThrowsErrorAsync(try controller.play()) { error in
            XCTAssertEqual(error as? PlaybackTransportError, .decodeFailed(revision.itemID),
                           "the output route is available, so a corrupt rebuild is a decode fault")
        }
    }

    func testBackendRebuildFailureWithAvailableRouteIsTypedDecodeFault() async throws {
        let path = storeURL(); defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = RefusingBackend()
        let controller = PlaybackController(store: store, backend: backend)
        let route = InterruptionRoute()
        controller.enableOutputLossPause(source: route)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        try controller.play()
        backend.currentTime = 20
        backend.failsLoad = true

        await XCTAssertThrowsErrorAsync(try await controller.recoverFromRouteChange()) { error in
            XCTAssertEqual(error as? PlaybackTransportError, .decodeFailed(revision.itemID))
        }
        XCTAssertEqual(controller.livePositionSeconds, 20)
        XCTAssertFalse(controller.isPlaying)
    }

    /// A backend whose start can be refused and whose rebuild can fail, so the
    /// typed transport outcomes are driven causally rather than inferred.
    final class RefusingBackend: PlaybackBackend {
        var duration: TimeInterval = 42
        var currentTime: TimeInterval = 0
        var isPlaying = false
        var rate: Float = 1
        var volume: Float = 1
        var refusesPlay = false
        var failsLoad = false
        private(set) var loadCount = 0
        private(set) var playCount = 0
        private(set) var loadedGeneration: UInt64 = 0
        var completionHandler: (@MainActor @Sendable (UInt64, Bool) -> Void)?

        func load(url: URL) throws {
            if failsLoad { throw CocoaError(.fileReadCorruptFile) }
            loadCount += 1; loadedGeneration += 1; isPlaying = false
        }
        func play() -> Bool {
            playCount += 1
            isPlaying = !refusesPlay
            return isPlaying
        }
        func pause() { isPlaying = false }
        func stop() { isPlaying = false }
        func finish(successfully: Bool) { completionHandler?(loadedGeneration, successfully) }
    }
}
