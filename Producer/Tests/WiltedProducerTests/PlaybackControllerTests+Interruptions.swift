import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

/// A speaker that never makes a sound: it records what it was asked to say and finishes on demand.
@MainActor
final class StubSpeaker: BulletinSpeaking {
    var canStart = true
    var onAttempt: (@MainActor () -> Void)?
    var declinedText: String?
    var declinedTexts: Set<String> = []
    var onDecline: (@MainActor (String) -> Void)?
    var reentrantStop = false
    var onStop: (@MainActor () -> Void)?
    var completions: [@MainActor () -> Void] = []
    private(set) var spoken: [String] = []
    private(set) var playbackVolumes: [Float] = []
    private(set) var stopCount = 0
    private var finished: (@MainActor () -> Void)?

    func speak(_ text: String, playbackVolume: Float, finished: @escaping @MainActor () -> Void) -> Bool {
        onAttempt?()
        guard canStart else { return false }
        guard text != declinedText, !declinedTexts.contains(text) else {
            onDecline?(text)
            return false
        }
        spoken.append(text)
        playbackVolumes.append(playbackVolume)
        self.finished = finished
        completions.append(finished)
        return true
    }

    func stop() {
        stopCount += 1
        let done = finished
        finished = nil
        if reentrantStop { done?() }
        onStop?()
    }

    /// The speech ends by itself.
    func finishSpeaking() {
        let done = finished
        finished = nil
        done?()
    }
}

@MainActor
final class InterruptionRoute: MacAudioRouteSource {
    var route: MacAudioRoute? = MacAudioRoute(device: 10, source: 1, jackConnected: true)
    var changed: (@MainActor () -> Void)?
    var starts = 0
    var stops = 0
    var reads = 0
    var beforeRead: (@MainActor () -> Void)?
    var canRegister = true
    var monitoringAvailable = true
    func start(changed: @escaping @MainActor () -> Void) -> Bool {
        starts += 1
        self.changed = changed
        return canRegister
    }
    func currentRoute() -> MacAudioRoute? {
        reads += 1
        beforeRead?()
        return monitoringAvailable ? route : nil
    }
    func stop() { stops += 1; changed = nil }
}

@MainActor
final class InterruptionBackend: PlaybackBackend {
    var duration: TimeInterval = 42
    var currentTime: TimeInterval = 0 { didSet { afterRestore?() } }
    var afterRestore: (@MainActor () -> Void)?
    var isPlaying = false
    var acceptsPlay = true
    var rate: Float = 1
    var volume: Float = 1
    var resetsPositionWhenPaused = false
    var loadedGeneration: UInt64 = 0
    var completionHandler: (@MainActor @Sendable (UInt64, Bool) -> Void)?
    var playCount = 0
    func load(url: URL) throws { loadedGeneration += 1; currentTime = 0; isPlaying = false }
    func play() -> Bool { playCount += 1; isPlaying = acceptsPlay; return isPlaying }
    func pause() {
        isPlaying = false
        if resetsPositionWhenPaused { currentTime = 0 }
    }
    func stop() { isPlaying = false }
}

/// The wall clock the interruption engine reads, moved by hand. Sleeps never return unless the
/// test lets a long one (the speech watchdog) through.
final class TestWallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var firesWatchdog = false

    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    var clock: PlaybackInterruptionClock {
        PlaybackInterruptionClock(
            now: { [self] in now },
            sleep: { [self] seconds in
                if seconds >= 20, firesWatchdog { return }
                try await Task.sleep(for: .seconds(3600))
            })
    }
}

@MainActor
private final class MeterClock { var now: TimeInterval = 1_000 }

@MainActor
extension PlaybackControllerTests {
    struct InterruptionRig {
        let controller: PlaybackController
        let backend: InterruptionBackend
        let route: InterruptionRoute
        let speaker: StubSpeaker
        let wall: TestWallClock
        let root: URL
    }

    func interruptionRig(
        shouldSpeakHeadline: @escaping @MainActor (Bulletin) -> Bool = { _ in true },
        didStartHeadline: @escaping @MainActor (Bulletin) -> Void = { _ in },
        firesWatchdog: Bool = false, name: String = #function
    ) async throws -> InterruptionRig {
        let path = storeURL(name)
        let store = try LocalLibraryStore(url: path)
        let (_, revision) = try fixture()
        let backend = InterruptionBackend()
        let controller = PlaybackController(store: store, backend: backend)
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        let speaker = StubSpeaker()
        let wall = TestWallClock()
        wall.firesWatchdog = firesWatchdog
        let route = InterruptionRoute()
        controller.enableInterruptions(
            speaker: speaker, clock: wall.clock, routeSource: route,
            shouldSpeakHeadline: shouldSpeakHeadline, didStartHeadline: didStartHeadline)
        return InterruptionRig(controller: controller, backend: backend, route: route, speaker: speaker, wall: wall,
                               root: path.deletingLastPathComponent())
    }

    func podcastInterruptionRig(name: String = #function) async throws -> (rig: InterruptionRig, successorID: ItemID) {
        let path = storeURL(name)
        let root = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: path)
        let first = try await queueRevision(index: 7, root: root, store: store)
        let second = try await queueRevision(index: 8, root: root, store: store)
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: [first.revision.itemID, second.revision.itemID],
            currentEpisodeID: first.revision.itemID
        ))
        let backend = InterruptionBackend()
        let controller = PlaybackController(store: store, backend: backend)
        await controller.restorePodcastQueue()
        let speaker = StubSpeaker()
        let wall = TestWallClock()
        let route = InterruptionRoute()
        controller.enableInterruptions(speaker: speaker, clock: wall.clock, routeSource: route)
        return (
            InterruptionRig(controller: controller, backend: backend, route: route, speaker: speaker, wall: wall,
                            root: root),
            second.revision.itemID
        )
    }

    func bulletin(
        _ id: String, _ kind: BulletinKind = .alert, _ severity: BulletinSeverity = .extreme, at now: Date
    ) throws -> Bulletin {
        try Bulletin(id: id, kind: kind, text: "Bulletin \(id).", severity: severity,
                     issuedAt: now, expiresAt: now.addingTimeInterval(3600))
    }

    func testPlaybackResumesAtTheStoredPositionAfterASpokenBulletin() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let controller = rig.controller
        try controller.play()
        rig.backend.currentTime = 10

        controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "an arriving extreme alert waits for an ad break")
        XCTAssertTrue(rig.backend.isPlaying)
        controller.adBreakReached()
        XCTAssertEqual(rig.speaker.spoken, ["Bulletin tornado."])
        XCTAssertFalse(rig.backend.isPlaying, "program audio is held while speaking")
        XCTAssertEqual(controller.speakingBulletin?.id, "tornado")

        rig.backend.currentTime = 10.03 // drift inside the hold is not a seek
        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying, "playback resumes")
        XCTAssertEqual(rig.backend.currentTime, 10, accuracy: 0.0001, "at the position it was held at")
        XCTAssertNil(controller.speakingBulletin)
        XCTAssertTrue(controller.isPlaying)
    }

    func testRestartStopsSpeechBeforeProgramAndInvalidatesReentrantCompletion() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = 15
        rig.controller.deliverBulletin(try bulletin("story", at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())
        let oldCompletion = try XCTUnwrap(rig.speaker.completions.first)
        let stopsBeforeRestart = rig.speaker.stopCount
        rig.speaker.reentrantStop = true

        try await rig.controller.restart()
        oldCompletion()

        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.currentTime, 0)
        XCTAssertNil(rig.controller.speakingBulletin)
        XCTAssertGreaterThan(rig.speaker.stopCount, stopsBeforeRestart)
        XCTAssertTrue(rig.controller.isPlaying, "the old completion must not undo the restart")
    }

    func testBulletinResumeRefusalIsReportedAndKeepsHeldPositionForRetry() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        var reported: PlaybackTransportError?
        rig.controller.transportFailureHandler = { reported = $0 }
        try rig.controller.play()
        rig.backend.currentTime = 15
        rig.controller.deliverBulletin(try bulletin("story", at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())
        rig.backend.acceptsPlay = false

        rig.speaker.finishSpeaking()

        let itemID = try XCTUnwrap(rig.controller.itemID)
        XCTAssertEqual(reported, .backendRefused(itemID))
        XCTAssertFalse(rig.backend.isPlaying)
        XCTAssertEqual(rig.controller.livePositionSeconds, 15)
        XCTAssertNil(rig.controller.speakingBulletin)
        rig.backend.acceptsPlay = true
        try rig.controller.play()
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.currentTime, 15)
    }

    func testMidEpisodeHeadlinesResumeWhenAudioAdvancesBeforePause() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = 10
        for id in ["first", "second"] {
            rig.controller.deliverBulletin(try bulletin(id, .headline, .unknown, at: rig.wall.now))
        }
        rig.route.beforeRead = { [backend = rig.backend] in
            if backend.isPlaying { backend.currentTime = 10.12 }
        }
        XCTAssertTrue(rig.controller.adBreakReached())
        rig.speaker.finishSpeaking()
        XCTAssertEqual(rig.speaker.spoken.count, 2)
        XCTAssertFalse(rig.backend.isPlaying)
        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.currentTime, 10, accuracy: 0.0001)
    }

    func testFinalHeadlinesAdvanceWithoutRestartingTheFinishedPodcast() async throws {
        let (rig, successorID) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.093
        for id in ["first", "second"] {
            rig.controller.deliverBulletin(try bulletin(id, .headline, .unknown, at: rig.wall.now))
        }
        XCTAssertTrue(rig.controller.adBreakReached())
        let playsBeforeHeadlines = rig.backend.playCount
        rig.speaker.finishSpeaking()
        XCTAssertFalse(rig.backend.isPlaying)
        rig.speaker.finishSpeaking()
        XCTAssertEqual(rig.backend.playCount, playsBeforeHeadlines)
        await waitUntil { rig.controller.itemID == successorID }
        await drainCompletionHandlers(rig.controller)
        XCTAssertEqual(rig.controller.itemID, successorID)
        XCTAssertTrue(rig.backend.isPlaying)
    }

    func testHeadlineAtEpisodeEndRestoresAfterPauseResetsTheBackendPosition() async throws {
        let (rig, successorID) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.136
        rig.backend.resetsPositionWhenPaused = true

        rig.controller.deliverBulletin(try bulletin("last-headline", .headline, .unknown, at: rig.wall.now))
        rig.controller.adBreakReached()
        XCTAssertEqual(rig.backend.currentTime, 0, "the backend resets its cursor as the hold begins")

        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying, "playback resumes after the headline")
        XCTAssertEqual(rig.backend.currentTime, rig.backend.duration - 0.136, accuracy: 0.0001)

        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        await waitUntil { rig.controller.itemID == successorID }
        await drainCompletionHandlers(rig.controller)
        XCTAssertEqual(rig.controller.itemID, successorID, "natural completion loads the queued successor")
        XCTAssertTrue(rig.backend.isPlaying, "the successor starts automatically")
    }

    func testNaturalEOFWaitsForFinalHeadlineBeforeAdvancingQueue() async throws {
        let (rig, successorID) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.05
        let completedID = try XCTUnwrap(rig.controller.itemID)
        rig.controller.deliverBulletin(try bulletin("last-headline", .headline, .unknown, at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())

        var completions = 0
        rig.controller.podcastCompletionHandler = { _ in completions += 1 }
        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        XCTAssertEqual(completions, 0, "the accepted EOF waits until the spoken batch completes")
        XCTAssertEqual(rig.controller.itemID, completedID)
        XCTAssertNotNil(rig.controller.speakingBulletin)

        rig.speaker.finishSpeaking()
        await waitUntil { rig.controller.itemID == successorID }
        await drainCompletionHandlers(rig.controller)
        XCTAssertEqual(rig.controller.itemID, successorID)
        XCTAssertEqual(completions, 1, "the finished episode is completed exactly once")
    }

    func testPauseAfterAcceptedHeadlineEOFKeepsCompletionButDoesNotAdvance() async throws {
        let (rig, _) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.05
        let completedID = try XCTUnwrap(rig.controller.itemID)
        rig.controller.deliverBulletin(try bulletin("last-headline", .headline, .unknown, at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())

        var completions = 0
        rig.controller.podcastCompletionHandler = { _ in completions += 1 }
        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        XCTAssertNotNil(rig.controller.speakingBulletin)
        try rig.controller.pauseAudio()
        await waitUntil { rig.controller.completionHandlersInFlightForTesting == 0 }

        XCTAssertEqual(completions, 1, "Pause after accepted EOF does not discard natural completion")
        XCTAssertEqual(rig.controller.itemID, completedID, "an explicit pause prevents queue advance")
        XCTAssertFalse(rig.backend.isPlaying)
    }

    func testRouteLossAfterAcceptedHeadlineEOFCompletesWithoutAdvancingOrPlaying() async throws {
        let (rig, _) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.05
        let completedID = try XCTUnwrap(rig.controller.itemID)
        rig.controller.deliverBulletin(try bulletin("last-headline", .headline, .unknown, at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())

        var completions = 0
        rig.controller.podcastCompletionHandler = { _ in completions += 1 }
        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        XCTAssertNotNil(rig.controller.speakingBulletin)

        rig.route.route = nil
        rig.route.changed?()
        await waitUntil { rig.controller.completionHandlersInFlightForTesting == 0 }

        XCTAssertEqual(completions, 1, "route loss preserves the accepted natural completion")
        XCTAssertEqual(rig.controller.itemID, completedID, "route loss prevents queue advancement")
        XCTAssertFalse(rig.backend.isPlaying, "route loss prevents audible resume")
    }

    func testSyntheticFinalFrameAndLaterDecoderEOFCompleteOnlyOnce() async throws {
        let (rig, successorID) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.05
        rig.controller.deliverBulletin(try bulletin("last-headline", .headline, .unknown, at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())

        var completions = 0
        rig.controller.podcastCompletionHandler = { _ in completions += 1 }
        rig.speaker.finishSpeaking()
        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        await waitUntil { rig.controller.itemID == successorID }
        await drainCompletionHandlers(rig.controller)

        XCTAssertEqual(completions, 1, "the synthetic final-frame finish owns the later decoder callback")
    }

    func testSeekCancelsDeferredEOFAndRearmsTheBackend() async throws {
        let (rig, successorID) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.05
        let completedID = try XCTUnwrap(rig.controller.itemID)
        rig.controller.deliverBulletin(try bulletin("last-headline", .headline, .unknown, at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())

        var completions = 0
        rig.controller.podcastCompletionHandler = { _ in completions += 1 }
        let oldGeneration = rig.backend.loadedGeneration
        rig.backend.completionHandler?(oldGeneration, true)
        XCTAssertEqual(completions, 0)

        try await rig.controller.seek(to: 10)
        XCTAssertGreaterThan(rig.backend.loadedGeneration, oldGeneration)
        XCTAssertEqual(rig.controller.itemID, completedID)
        XCTAssertEqual(completions, 0, "the seek invalidates the old run's accepted EOF")

        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        await waitUntil { rig.controller.itemID == successorID }
        await drainCompletionHandlers(rig.controller)
        XCTAssertEqual(completions, 1, "the reloaded run's real end remains armed")
    }

    func testPlayCancelsDeferredEOFAndRearmsTheBackend() async throws {
        let (rig, successorID) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 1
        rig.controller.deliverBulletin(try bulletin("headline", .headline, .unknown, at: rig.wall.now))
        XCTAssertTrue(rig.controller.adBreakReached())

        var completions = 0
        rig.controller.podcastCompletionHandler = { _ in completions += 1 }
        let oldGeneration = rig.backend.loadedGeneration
        let heldPosition = try XCTUnwrap(rig.controller.interruptions?.heldCheckpoint?.positionSeconds)
        let speechCommandGeneration = rig.controller.commandGeneration
        rig.backend.completionHandler?(oldGeneration, true)
        try rig.controller.play()
        XCTAssertGreaterThan(rig.backend.loadedGeneration, oldGeneration)
        XCTAssertEqual(rig.controller.commandGeneration, speechCommandGeneration,
                       "reloading the decoder keeps the active speech callback current")
        XCTAssertEqual(rig.backend.currentTime, heldPosition, accuracy: 0.0001,
                       "explicit Play preserves the held cursor")
        XCTAssertEqual(completions, 0)

        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.currentTime, heldPosition, accuracy: 0.0001)
        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        await waitUntil { rig.controller.itemID == successorID }
        await drainCompletionHandlers(rig.controller)
        XCTAssertEqual(completions, 1, "Play arms a new run without completing the superseded EOF")
    }

    func testHeadlineAtEpisodeEndRestoresAfterTheBackendWrapsToZeroDuringSpeech() async throws {
        let (rig, successorID) = try await podcastInterruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = rig.backend.duration - 0.136

        rig.controller.deliverBulletin(try bulletin("last-headline", .headline, .unknown, at: rig.wall.now))
        rig.controller.adBreakReached()
        rig.backend.currentTime = 0 // The paused player reports an EOF wrap during the headline.
        rig.speaker.finishSpeaking()

        XCTAssertTrue(rig.backend.isPlaying, "playback resumes after the headline")
        XCTAssertEqual(rig.backend.currentTime, rig.backend.duration - 0.136, accuracy: 0.0001)

        rig.backend.completionHandler?(rig.backend.loadedGeneration, true)
        await waitUntil { rig.controller.itemID == successorID }
        await drainCompletionHandlers(rig.controller)
        XCTAssertEqual(rig.controller.itemID, successorID, "natural completion loads the queued successor")
    }

    func testHeadlineSpeakerReceivesTheCurrentPlaybackVolume() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.controller.setVolume(0.35)
        try rig.controller.play()

        rig.controller.deliverBulletin(try bulletin("story-one", .headline, .unknown, at: rig.wall.now))
        rig.controller.adBreakReached()
        XCTAssertEqual(rig.speaker.playbackVolumes, [0.35])
        rig.speaker.finishSpeaking()

        rig.controller.setVolume(0.6)
        rig.controller.deliverBulletin(try bulletin("story-two", .headline, .unknown, at: rig.wall.now))
        rig.controller.adBreakReached()
        XCTAssertEqual(rig.speaker.playbackVolumes, [0.35, 0.6])
    }

    func testStartingAHeadlineDropsAQueuedRewordingAndResumesPlayback() async throws {
        var storyWasHeard = false
        let rig = try await interruptionRig(
            shouldSpeakHeadline: { _ in !storyWasHeard },
            didStartHeadline: { _ in storyWasHeard = true })
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = 4
        let now = rig.wall.now
        let first = try Bulletin(
            id: "headline:wire-a", kind: .headline, text: "Hakeem Jeffries weighs data center plans",
            severity: .unknown, issuedAt: now, expiresAt: now.addingTimeInterval(3600))
        let reworded = try Bulletin(
            id: "headline:wire-b", kind: .headline, text: "A new server campus draws congressional scrutiny",
            severity: .unknown, issuedAt: now.addingTimeInterval(1), expiresAt: now.addingTimeInterval(3601))

        rig.controller.deliverBulletin(first)
        rig.controller.deliverBulletin(reworded)
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "both headlines wait before the story is heard")

        rig.backend.currentTime = 5.2
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "changing playback position does not start a batch")
        rig.controller.adBreakReached()
        XCTAssertEqual(rig.speaker.spoken, [first.text])
        XCTAssertTrue(storyWasHeard)
        XCTAssertEqual(rig.controller.speakingBulletin?.id, first.id)
        XCTAssertFalse(rig.backend.isPlaying)

        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying, "the skipped rewording does not leave playback held")
        XCTAssertEqual(rig.backend.currentTime, 5.2, accuracy: 0.0001)
        rig.wall.now = now.addingTimeInterval(122)
        XCTAssertEqual(rig.speaker.spoken, [first.text], "the queued story stays removed")
        XCTAssertNil(rig.controller.speakingBulletin)
        XCTAssertTrue(rig.backend.isPlaying)
    }

    func testAnAccumulatedHeadlineWaitsAcrossEpisodeChangesForAnAdBreak() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let controller = rig.controller
        try controller.play()
        rig.backend.currentTime = 30
        controller.deliverBulletin(try bulletin("story", .headline, .unknown, at: rig.wall.now))
        for seconds in [61.0, 600, 1_200] { // the headline expires after an hour
            rig.wall.now = rig.wall.now.addingTimeInterval(seconds)
            rig.backend.currentTime += seconds
            XCTAssertTrue(rig.speaker.spoken.isEmpty, "a timer never speaks a headline, after \(seconds) s")
        }

        let (_, revision) = try fixture()
        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        try controller.play()
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "the next episode start is not a bulletin trigger")
        controller.adBreakReached()
        XCTAssertEqual(rig.speaker.spoken, ["Bulletin story."], "the next episode's start is a boundary")
        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.currentTime, 0, accuracy: 0.0001, "the new episode starts from its beginning")
    }

    func testSevereAlertWaitsPastTheFormerDeadlineUntilAnAdBreak() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.controller.deliverBulletin(try bulletin("storm", .alert, .severe, at: rig.wall.now))
        XCTAssertTrue(rig.speaker.spoken.isEmpty)
        rig.wall.now = rig.wall.now.addingTimeInterval(61)
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "severe weather follows the same ad-break rule")
        rig.controller.adBreakReached()
        XCTAssertEqual(rig.speaker.spoken, ["Bulletin storm."])
    }

    func testABulletinArrivingWhilePausedIsNotSpoken() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let controller = rig.controller
        XCTAssertFalse(rig.backend.isPlaying)

        controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "nothing is spoken over silence")
        XCTAssertFalse(rig.backend.isPlaying, "and nothing starts playing")
        XCTAssertNil(controller.speakingBulletin)

        try controller.play()
        XCTAssertTrue(rig.speaker.spoken.isEmpty, "starting playback does not start an accumulated batch")
        controller.adBreakReached()
        XCTAssertEqual(rig.speaker.spoken, ["Bulletin tornado."], "the next marked break plays the batch")
    }

    func testThePublishedStateStaysPlayingAndListeningStatisticsDoNotGrowDuringSpeech() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let controller = rig.controller
        let meter = MeterClock()
        controller.listeningClock = { meter.now }
        try controller.play()
        meter.now += 5
        rig.backend.currentTime = 5

        controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        controller.adBreakReached()
        meter.now += 30 // speech
        XCTAssertTrue(controller.isPlaying, "the published state stays playing")
        XCTAssertTrue(controller.liveIsPlaying, "and so does the live state the sync sample reads")
        try await controller.checkpoint() // the periodic checkpoint runs mid-speech
        XCTAssertTrue(controller.isPlaying, "a checkpoint does not turn the hold into a pause")
        XCTAssertEqual(controller.explicitHoldSerial, 0, "the hold is not an explicit pause")

        rig.speaker.finishSpeaking()
        meter.now += 3
        controller.meterListening()
        XCTAssertEqual(controller.lifetimeMeter.playedSeconds, 8, accuracy: 0.0001,
                       "5 seconds before and 3 after; the 30 spoken seconds are not listening")
    }

    func testAListenerPauseDuringSpeechStopsItAndLeavesPlaybackPausedAtTheHeldPosition() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let controller = rig.controller
        try controller.play()
        rig.backend.currentTime = 10
        controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        controller.adBreakReached()

        try await controller.pause()
        XCTAssertEqual(rig.speaker.stopCount, 1)
        XCTAssertFalse(rig.backend.isPlaying)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertNil(controller.speakingBulletin)
        XCTAssertEqual(rig.backend.currentTime, 10, accuracy: 0.0001)
        rig.speaker.finishSpeaking()
        XCTAssertFalse(rig.backend.isPlaying, "a late completion does not restart audio the listener paused")
    }

    func testSkipStopsSpeechAndResumes() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = 7
        rig.controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        rig.controller.adBreakReached()

        rig.controller.skipSpokenBulletin()
        XCTAssertEqual(rig.speaker.stopCount, 1)
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.currentTime, 7, accuracy: 0.0001)
        XCTAssertNil(rig.controller.speakingBulletin)
    }

    func testChangingItemsDuringSpeechCutsTheSpeech() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let controller = rig.controller
        try controller.play()
        controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        controller.adBreakReached()
        let (_, revision) = try fixture()

        try await controller.load(revision: revision, mediaURL: URL(fileURLWithPath: "/tmp/audio.m4a"))
        XCTAssertEqual(rig.speaker.stopCount, 1)
        XCTAssertNil(controller.speakingBulletin)
        XCTAssertFalse(rig.backend.isPlaying, "a load does not resume the old item")
    }

    func testTurningInterruptionsOffMidSpeechResumesPlayback() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        rig.controller.adBreakReached()

        rig.controller.disableInterruptions()
        XCTAssertFalse(rig.controller.interruptionsEnabled)
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertNil(rig.controller.speakingBulletin)
        rig.controller.deliverBulletin(try bulletin("another", at: rig.wall.now))
        XCTAssertEqual(rig.speaker.spoken.count, 1, "nothing is spoken once off")
    }
}
