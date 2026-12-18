import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedPlayback
import AVFoundation
import XCTest
@testable import WiltediOS

/// Records every call so a test can assert what the player asked of the engine.
final class PlayerFakeEngine: ListenerAudioEngine, LibraryRateAdjustable, LibraryRunAwareCompletingAudioEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var _currentTime = 0.0
    private var _isPlaying = false
    private var handler: (@Sendable (UInt64, Bool) -> Void)?
    private var runHandler: (@Sendable (UInt64, UInt64?, Bool) -> Void)?
    private var legacyHandler: (@Sendable (UInt64) -> Void)?
    private var generation: UInt64 = 0
    private var playbackRunID: UInt64?
    var duration = 600.0
    var rate: Float = 1
    var refusePlay = false
    var failLoad = false
    private(set) var loads: [URL] = []
    private(set) var pauseCount = 0

    var currentTime: Double {
        get { lock.withLock { _currentTime } }
        set { lock.withLock { _currentTime = newValue } }
    }
    var isPlaying: Bool {
        get { lock.withLock { _isPlaying } }
        set { lock.withLock { _isPlaying = newValue } }
    }

    func load(url: URL) throws { try load(url: url, completionGeneration: 0) }
    func load(url: URL, completionGeneration: UInt64) throws {
        if failLoad { throw CocoaError(.fileReadCorruptFile) }
        loads.append(url)
        generation = completionGeneration
        currentTime = 0
    }
    func play() -> Bool {
        guard !refusePlay else { return false }
        isPlaying = true
        return true
    }
    func pause() { pauseCount += 1; isPlaying = false }
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64, Bool) -> Void) { self.handler = handler }
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64) -> Void) { self.legacyHandler = handler }
    func installCompletionHandler(_ handler: @escaping @Sendable (UInt64, UInt64?, Bool) -> Void) { runHandler = handler }
    func setPlaybackRunID(_ runID: UInt64?) -> Bool { playbackRunID = runID; return true }
    func consumeSuccessfulCompletion(for runID: UInt64) -> Bool { false }
    var activeRunID: UInt64? { playbackRunID }

    /// The file played out: the engine stops and reports the load it finished.
    func finishNaturally(reporting reported: UInt64? = nil, reportingRun run: UInt64? = nil, successfully: Bool = true) {
        isPlaying = false
        currentTime = duration
        let gen = reported ?? generation
        let runID: UInt64?
        if let run { runID = run } else { runID = playbackRunID }
        runHandler?(gen, runID, successfully)
        handler?(gen, successfully)
        if successfully { legacyHandler?(gen) }
    }

    func queuedFinish(successfully: Bool = true) -> () -> Void {
        isPlaying = false
        currentTime = duration
        let gen = generation
        let runID = playbackRunID
        let runCallback = runHandler
        let callback = handler
        let legacy = legacyHandler
        return {
            runCallback?(gen, runID, successfully)
            callback?(gen, successfully)
            if successfully { legacy?(gen) }
        }
    }

    func reportCompletion(forRun runID: UInt64, successfully: Bool) {
        runHandler?(generation, runID, successfully)
    }
}

/// An engine with no speed control.
private final class FixedSpeedEngine: ListenerAudioEngine, @unchecked Sendable {
    var duration = 60.0
    var currentTime = 0.0
    var isPlaying = false
    func load(url: URL) throws {}
    func play() -> Bool { isPlaying = true; return true }
    func pause() { isPlaying = false }
}

final class PlayerFakeSession: ListenerAudioSession, @unchecked Sendable {
    private(set) var activations = 0
    private(set) var deactivations = 0
    var failActivation = false
    func activate() throws {
        if failActivation { throw CocoaError(.featureUnsupported) }
        activations += 1
    }
    func deactivate() { deactivations += 1 }
}

final class PlayerFakeNowPlaying: ListenerNowPlaying, @unchecked Sendable {
    struct Update: Equatable { let title: String; let duration: Double; let position: Double; let rate: Double }
    private(set) var updates: [Update] = []
    private(set) var clears = 0
    func update(title: String, duration: Double, position: Double, rate: Double) {
        updates.append(Update(title: title, duration: duration, position: position, rate: rate))
    }
    func clear() { clears += 1 }
}

@MainActor final class PlayerFakeRemote: LibraryRemoteCommands {
    private(set) var handler: (@MainActor (LibraryRemoteCommand) -> Bool)?
    private(set) var installs = 0
    func install(handler: @escaping @MainActor (LibraryRemoteCommand) -> Bool) { installs += 1; self.handler = handler }
    private(set) var skipIntervals: (back: TimeInterval, forward: TimeInterval)?
    func setSkipIntervals(back: TimeInterval, forward: TimeInterval) { skipIntervals = (back, forward) }
}

@MainActor final class PlayerFakeEvents: LibrarySessionEvents {
    private var handler: (@MainActor (LibrarySessionEvent) -> Void)?
    func observe(_ handler: @escaping @MainActor (LibrarySessionEvent) -> Void) { self.handler = handler }
    func send(_ event: LibrarySessionEvent) { handler?(event) }
}

@MainActor
final class LibraryPlayerTests: XCTestCase {
    let item = LibraryPlayer.Item(
        entryID: try! ItemID(rawValue: "entry-1"), title: "Episode One", showTitle: "Show",
        fileURL: URL(fileURLWithPath: "/nonexistent/wilted-player-test.mp3"))

    struct Rig {
        let player: LibraryPlayer
        let engine: PlayerFakeEngine
        let session: PlayerFakeSession
        let nowPlaying: PlayerFakeNowPlaying
        let remote: PlayerFakeRemote
        let events: PlayerFakeEvents
    }

    func makeRig(
        engine: PlayerFakeEngine = PlayerFakeEngine(), tick: Duration = .seconds(3600),
        engineStopGrace: Duration = LibraryPlayer.defaultEngineStopGrace
    ) -> Rig {
        let session = PlayerFakeSession(), nowPlaying = PlayerFakeNowPlaying(), remote = PlayerFakeRemote(), events = PlayerFakeEvents()
        let player = LibraryPlayer(
            engine: engine, session: session, nowPlaying: nowPlaying, remoteCommands: remote,
            sessionEvents: events, tickInterval: tick, engineStopGrace: engineStopGrace)
        return Rig(player: player, engine: engine, session: session, nowPlaying: nowPlaying, remote: remote, events: events)
    }

    /// The live adapter's observers hold it weakly. Built inline, as the production player does,
    /// it must still deliver a real system interruption and its resume hint (2026-12-18 car drive:
    /// Maps prompts paused playback and nothing resumed).
    func testTheLiveSessionAdapterKeepsDeliveringInterruptionsAfterSetup() async {
        let engine = PlayerFakeEngine()
        let player = LibraryPlayer(
            engine: engine, session: PlayerFakeSession(), nowPlaying: PlayerFakeNowPlaying(),
            remoteCommands: PlayerFakeRemote(), sessionEvents: AVAudioSessionEvents(),
            tickInterval: .seconds(3600))
        XCTAssertTrue(player.start(item, at: 120))
        let center = NotificationCenter.default
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        await waitUntil { player.status == .paused }
        center.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue])
        await waitUntil { player.status == .playing }
        XCTAssertTrue(engine.isPlaying, "the resume hint restarts playback")
        player.stop(reason: .explicitStop)
    }

    func testUnloadJournalRecordsBoundedStopAndInvalidationReasons() throws {
        let journalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("player-unload-reasons-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: journalURL) }
        let rig = makeRig()
        rig.player.journal = LibraryJournal(url: journalURL)

        XCTAssertTrue(rig.player.start(item, at: 42))
        rig.player.invalidateLoadedItem(reason: .queueRemoved)
        XCTAssertTrue(rig.player.start(item, at: 51))
        rig.player.stop(reason: .explicitStop)

        let journal = try String(contentsOf: journalURL, encoding: .utf8)
        let itemTag = PlaybackJournalRecord.itemTag(item.entryID)
        XCTAssertTrue(journal.contains("schema=2 stop reason=unload trigger=queue-removed item=\(itemTag) position=42.0"))
        XCTAssertTrue(journal.contains("schema=2 stop reason=unload trigger=explicit-stop item=\(itemTag) position=51.0"))
        XCTAssertFalse(journal.contains(item.entryID.rawValue), "the journal hashes the item identifier")
    }

    func waitUntil(_ condition: @escaping @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    /// Runs every main-actor job queued so far. The fake engine's completion handler hops onto the main
    /// actor with a `Task`; a job queued after it runs after it, so once this returns that hop has been
    /// handled. For checks that a completion changed nothing, where there is no condition to wait for.
    func drainMainActor() async { await Task { @MainActor in }.value }

    func testNaturalCompletionInvalidationClearsResumeAccessButPreservesCapturedOwnership() async throws {
        let rig = makeRig()
        XCTAssertTrue(rig.player.start(item, at: 0))
        rig.player.setRate(1.5)
        let retainedRemote = try XCTUnwrap(rig.remote.handler)
        rig.engine.finishNaturally()
        await waitUntil { rig.player.status == .ended }
        let completion = try XCTUnwrap(rig.player.naturalCompletion(after: item.entryID))
        var commanded = 0
        rig.player.onCommand = { commanded += 1 }
        rig.player.invalidateLoadedItem()
        XCTAssertNil(rig.player.item)
        XCTAssertNotNil(rig.remote.handler, "the system command handlers stay registered with nothing loaded")
        XCTAssertEqual(rig.nowPlaying.clears, 1)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.status, .idle)
        XCTAssertEqual(completion.duration, 600)
        XCTAssertEqual(completion.rate, 1.5)
        XCTAssertTrue(rig.player.owns(completion))
        XCTAssertEqual(commanded, 0)
        XCTAssertFalse(retainedRemote(.play), "an old remote closure cannot reload invalidated audio")
        XCTAssertTrue(rig.player.owns(completion))
        XCTAssertFalse(rig.player.play(), "direct play has no loaded item to replay")
        XCTAssertFalse(rig.player.owns(completion), "a real direct play command still supersedes natural continuation")
        XCTAssertEqual(commanded, 1)
        XCTAssertEqual(rig.engine.loads, [item.fileURL])
    }

    func testPodcastChapterNavigationKeepsTitleIdentityWhenMappedStartsCollapse() {
        let rig = makeRig()
        let episode = LibraryPlayer.Item(
            entryID: item.entryID, title: "Episode One", showTitle: "Show",
            fileURL: item.fileURL,
            podcastChapters: [
                PodcastChapterMark(title: "Opening", startSeconds: 0),
                PodcastChapterMark(title: "Sponsor", startSeconds: 0),
                PodcastChapterMark(title: "Interview", startSeconds: 0)
            ])
        XCTAssertTrue(rig.player.start(episode, at: 0, autoplay: false))
        XCTAssertEqual(rig.player.currentPodcastChapterTitle, "Opening")

        rig.player.selectNextPodcastChapter()
        XCTAssertEqual(rig.player.position, 0)
        XCTAssertEqual(rig.player.currentPodcastChapterIndex, 1)
        XCTAssertEqual(rig.player.currentPodcastChapterTitle, "Sponsor")
        rig.player.selectNextPodcastChapter()
        XCTAssertEqual(rig.player.currentPodcastChapterIndex, 2)
        XCTAssertEqual(rig.player.currentPodcastChapterTitle, "Interview")
        rig.player.selectPreviousPodcastChapter()
        XCTAssertEqual(rig.player.currentPodcastChapterIndex, 1)
        XCTAssertEqual(rig.player.currentPodcastChapterTitle, "Sponsor")
    }

    func testEveryListenerTransportRevokesInvalidatedNaturalCompletion() async throws {
        for command in 0..<4 {
            let rig = makeRig()
            XCTAssertTrue(rig.player.start(item, at: 0))
            rig.engine.finishNaturally()
            await waitUntil { rig.player.status == .ended }
            let completion = try XCTUnwrap(rig.player.naturalCompletion(after: item.entryID))
            rig.player.invalidateLoadedItem()
            switch command {
            case 0: rig.player.pause()
            case 1: rig.player.seek(to: 50)
            case 2: rig.player.stop()
            default:
                let next = LibraryPlayer.Item(entryID: try ItemID(rawValue: "entry-2"), title: "Next", showTitle: "Show",
                    fileURL: URL(fileURLWithPath: "/nonexistent/next.mp3"))
                XCTAssertTrue(rig.player.start(next, at: 0))
            }
            XCTAssertFalse(rig.player.owns(completion))
            XCTAssertNil(rig.player.naturalCompletion(after: item.entryID))
            rig.player.stop()
        }
    }

    func testPausedLibraryInvalidationRemainsACommandAndHasNoCompletionOwnership() {
        let rig = makeRig()
        XCTAssertTrue(rig.player.start(item, at: 100))
        rig.player.pause()
        var commanded = 0
        rig.player.onCommand = { commanded += 1 }
        rig.player.invalidateLoadedItem()
        XCTAssertEqual(commanded, 1)
        XCTAssertNil(rig.player.item)
        XCTAssertNil(rig.player.naturalCompletion(after: item.entryID))
        XCTAssertFalse(rig.player.play())
    }

    // MARK: Play, pause, seek

    func testPlayLoadsActivatesSessionAndPublishesNowPlaying() {
        let rig = makeRig()
        XCTAssertTrue(rig.player.start(item, at: 90))
        XCTAssertEqual(rig.engine.loads, [item.fileURL])
        XCTAssertEqual(rig.session.activations, 1)
        XCTAssertTrue(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.player.duration, 600)
        XCTAssertEqual(rig.player.position, 90)
        XCTAssertEqual(rig.remote.installs, 1)
        XCTAssertEqual(rig.nowPlaying.updates.last, .init(title: "Episode One", duration: 600, position: 90, rate: 1))
    }

    func testStartPastTheEndIsClamped() {
        let rig = makeRig()
        rig.player.start(item, at: 9_999, autoplay: false)
        XCTAssertEqual(rig.player.position, 600)
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertFalse(rig.engine.isPlaying)
    }

    func testPauseStopsTheEngineAndReportsZeroRate() {
        let rig = makeRig()
        rig.player.start(item)
        rig.engine.currentTime = 42
        rig.player.pause()
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.position, 42)
        XCTAssertEqual(rig.nowPlaying.updates.last, .init(title: "Episode One", duration: 600, position: 42, rate: 0))
    }

    /// 2026-11-18: after two minutes suspended the engine resumed from its last seek, minutes before the pause (931 s).
    func testResumeRestoresThePausedPositionWhenTheEngineLostIt() {
        let rig = rigPausedWithALostEnginePosition()
        XCTAssertTrue(rig.player.play())
        XCTAssertEqual(rig.engine.currentTime, 931)
        XCTAssertEqual(rig.player.position, 931)
    }

    /// A player paused at 931 s whose engine has fallen back to 92 s, as after the suspension above.
    private func rigPausedWithALostEnginePosition() -> Rig {
        let engine = PlayerFakeEngine()
        engine.duration = 1600
        let rig = makeRig(engine: engine)
        rig.player.start(item)
        rig.player.seek(to: 92)
        rig.engine.currentTime = 931
        rig.player.pause()
        rig.engine.currentTime = 92
        return rig
    }

    func testASecondPauseOrRouteLossAfterTheEngineLostItsPositionKeepsThePause() throws {
        let rig = rigPausedWithALostEnginePosition()
        rig.player.pause()
        rig.events.send(.routeLost)
        rig.events.send(.interruptionBegan)
        rig.player.refreshPosition()
        XCTAssertEqual(rig.player.position, 931)
        XCTAssertEqual(rig.nowPlaying.updates.last?.position, 931)
        XCTAssertTrue(try XCTUnwrap(rig.remote.handler)(.play))
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.engine.currentTime, 931)
    }

    func testAResumeThatFailsOnceStillResumesFromThePause() {
        let rig = rigPausedWithALostEnginePosition()
        rig.session.failActivation = true
        XCTAssertFalse(rig.player.play())
        rig.events.send(.routeLost)
        rig.player.pause()
        rig.player.refreshPosition()
        XCTAssertEqual(rig.player.position, 931)
        rig.session.failActivation = false
        XCTAssertTrue(rig.player.play())
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.engine.currentTime, 931)
        XCTAssertEqual(rig.player.position, 931)
    }

    func testASkipWhilePausedMovesFromThePauseNotFromTheEngine() {
        let rig = rigPausedWithALostEnginePosition()
        rig.player.skipForward()
        let target = 931 + TimeInterval(rig.player.skipForwardSeconds)
        XCTAssertEqual(rig.player.position, target)
        rig.player.togglePlayPause()
        XCTAssertEqual(rig.engine.currentTime, target)
        rig.engine.currentTime = target + 20
        rig.player.togglePlayPause()
        XCTAssertEqual(rig.player.position, target + 20, "a pause while playing still takes the engine's time")
    }

    func testAnotherEpisodeStartedWhilePausedSavesThePauseForTheOutgoingOne() {
        let rig = rigPausedWithALostEnginePosition()
        var saved: [TimeInterval] = []
        rig.player.onWillReplaceItem = { _, position in saved.append(position) }
        let next = LibraryPlayer.Item(
            entryID: try! ItemID(rawValue: "entry-2"), title: "Episode Two", showTitle: "Show", fileURL: item.fileURL)
        XCTAssertTrue(rig.player.start(next, at: 5))
        XCTAssertEqual(saved, [931])
        XCTAssertEqual(rig.engine.currentTime, 5)
    }

    func testPlayedTimeIsReportedWithTheSpeedItWasHeardAt() {
        let rig = makeRig()
        var reports: [(TimeInterval, Double)] = []
        rig.player.onListened = { wall, rate in reports.append((wall, rate)) }
        rig.player.start(item)
        rig.player.setRate(1.5)
        rig.player.lastAccrual = ContinuousClock.now.advanced(by: .milliseconds(-60))  // 60 ms of playing, without waiting for it
        rig.player.pause()
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports[0].1, 1.5)
        XCTAssertGreaterThan(reports[0].0, 0.05)
        XCTAssertLessThan(reports[0].0, 1)
        rig.player.pause()
        XCTAssertEqual(reports.count, 1, "paused time is not listening")
    }

    func testTogglePlayPauseAlternates() {
        let rig = makeRig()
        rig.player.start(item)
        rig.player.togglePlayPause()
        XCTAssertEqual(rig.player.status, .paused)
        rig.player.togglePlayPause()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.session.activations, 2, "resuming re-activates the session")
    }

    func testSeekMovesTheEngineClampsAndUpdatesNowPlaying() {
        let rig = makeRig()
        rig.player.start(item)
        rig.player.seek(to: 300)
        XCTAssertEqual(rig.engine.currentTime, 300)
        XCTAssertEqual(rig.nowPlaying.updates.last?.position, 300)
        rig.player.seek(to: -5)
        XCTAssertEqual(rig.player.position, 0)
        rig.player.seek(to: 10_000)
        XCTAssertEqual(rig.engine.currentTime, 600)
    }

    func testSkipBackFifteenAndForwardThirty() {
        let rig = makeRig()
        rig.player.start(item, at: 100)
        rig.player.skipForward()
        XCTAssertEqual(rig.engine.currentTime, 130)
        rig.player.skipBack()
        XCTAssertEqual(rig.engine.currentTime, 115)
        rig.player.seek(to: 5)
        rig.player.skipBack()
        XCTAssertEqual(rig.engine.currentTime, 0, "skipping back never goes below the start")
    }

    func testRateReachesTheEngineAndNowPlaying() {
        let rig = makeRig()
        rig.player.start(item)
        rig.player.setRate(1.5)
        XCTAssertEqual(rig.engine.rate, 1.5)
        XCTAssertEqual(rig.nowPlaying.updates.last?.rate, 1.5)
        rig.player.setRate(9)
        XCTAssertEqual(rig.player.rate, 2, "speed is limited to what the engine accepts")
        rig.player.pause()
        XCTAssertEqual(rig.nowPlaying.updates.last?.rate, 0)
    }

    func testRateSurvivesLoadingAnotherFile() {
        let rig = makeRig()
        rig.player.setRate(1.25)
        rig.player.start(item)
        XCTAssertEqual(rig.engine.rate, 1.25)
    }

    func testEngineWithoutSpeedControlIgnoresRate() {
        let session = PlayerFakeSession()
        let player = LibraryPlayer(
            engine: FixedSpeedEngine(), session: session, nowPlaying: PlayerFakeNowPlaying(), remoteCommands: PlayerFakeRemote(),
            sessionEvents: PlayerFakeEvents())
        XCTAssertFalse(player.supportsRate)
        player.setRate(1.5)
        XCTAssertEqual(player.rate, 1)
    }

    // MARK: Failure

    func testEngineRefusalFailsInsteadOfClaimingToPlay() {
        let engine = PlayerFakeEngine()
        engine.refusePlay = true
        let rig = makeRig(engine: engine)
        XCTAssertFalse(rig.player.start(item))
        guard case .failed = rig.player.status else { return XCTFail("expected failure, got \(rig.player.status)") }
        XCTAssertFalse(rig.player.isPlaying)
    }

    func testSessionActivationFailureDoesNotStartTheEngine() {
        let rig = makeRig()
        rig.session.failActivation = true
        XCTAssertFalse(rig.player.start(item))
        XCTAssertFalse(rig.engine.isPlaying)
        guard case .failed = rig.player.status else { return XCTFail("expected failure") }
    }

    func testUnreadableFileFailsAndClearsTheItem() {
        let engine = PlayerFakeEngine()
        engine.failLoad = true
        let rig = makeRig(engine: engine)
        XCTAssertFalse(rig.player.start(item))
        XCTAssertNil(rig.player.item)
        XCTAssertFalse(rig.player.play(), "nothing is loaded to play")
        guard case .failed = rig.player.status else { return XCTFail("expected failure") }
    }

    // MARK: Interruptions and routes

    /// Also holds what `testInterruptionBeganPausesAndEndedWithHintResumes` and
    /// `testInterruptionEndedWithoutHintStaysPaused` checked: an interruption on an engine that is still
    /// playing, ended with and without iOS's resume hint.
    func testInterruptionNotificationWinsRaceWithTransientEngineStop() {
        for (label, transientStop, shouldResume) in [
            ("one false engine sample first, resume hint", true, true),
            ("engine still playing, resume hint", false, true),
            ("engine still playing, no resume hint", false, false)
        ] {
            let rig = makeRig()
            rig.player.start(item, at: 200)
            if transientStop {
                rig.engine.isPlaying = false
                rig.engine.currentTime = 0
                rig.player.refreshPosition()
                XCTAssertEqual(rig.player.status, .playing, "\(label): one false engine sample is not yet a user pause")
                XCTAssertEqual(rig.player.position, 200, "\(label): a stopped engine's reset playhead must not replace the saved checkpoint")
            }

            rig.events.send(.interruptionBegan)
            XCTAssertEqual(rig.player.status, .paused, "\(label): began pauses")
            XCTAssertFalse(rig.engine.isPlaying, "\(label): began leaves the engine stopped")
            rig.events.send(.interruptionEnded(shouldResume: shouldResume))
            if shouldResume {
                XCTAssertEqual(rig.player.status, .playing, "\(label): ended with the hint resumes")
                XCTAssertTrue(rig.engine.isPlaying, "\(label): the engine plays again")
                XCTAssertEqual(rig.engine.currentTime, 200, "\(label): resumes at the saved checkpoint")
            } else {
                XCTAssertEqual(rig.player.status, .paused, "\(label): ended without the hint stays paused")
            }
        }
    }

    func testCarPlayPlayAndToggleDuringStopGraceResumeFromLastConfirmedPosition() async throws {
        for command in [LibraryRemoteCommand.play, .togglePlayPause] {
            let rig = makeRig()
            rig.player.authorizePlayback = { _ in true }
            rig.player.start(item, at: 200)
            rig.engine.isPlaying = false
            rig.engine.currentTime = 0
            rig.player.refreshPosition()
            XCTAssertEqual(rig.player.status, .playing)
            XCTAssertEqual(rig.player.position, 200)

            let handler = try XCTUnwrap(rig.remote.handler)
            XCTAssertTrue(handler(command))
            await waitUntil { rig.engine.isPlaying }
            XCTAssertEqual(rig.engine.currentTime, 200, "\(command) must restore the saved playhead before resume")
        }
    }

    func testExplicitRemotePauseDuringStopGraceStillPauses() throws {
        let rig = makeRig()
        rig.player.start(item, at: 200)
        rig.engine.isPlaying = false
        rig.engine.currentTime = 0
        rig.player.refreshPosition()

        let handler = try XCTUnwrap(rig.remote.handler)
        XCTAssertTrue(handler(.pause))
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(rig.player.position, 200)
    }

    func testRemotePlayDuringActivePlaybackDoesNotRewindLiveEnginePosition() throws {
        let rig = makeRig()
        rig.player.start(item, at: 200)
        rig.engine.currentTime = 240
        rig.player.position = 200

        let handler = try XCTUnwrap(rig.remote.handler)
        XCTAssertTrue(handler(.play))
        XCTAssertEqual(rig.engine.currentTime, 240, "ordinary Play leaves a currently running engine at its live position")
        XCTAssertEqual(rig.player.position, 240)
    }

    func testInterruptionDuringPauseDoesNotResumeAfterwards() {
        let rig = makeRig()
        rig.player.start(item)
        rig.player.pause()
        rig.events.send(.interruptionBegan)
        rig.events.send(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(rig.player.status, .paused, "a person paused it; an interruption must not restart it")
    }

    func testManualPauseDuringInterruptionCancelsAutoResume() {
        let rig = makeRig()
        rig.player.start(item)
        rig.events.send(.interruptionBegan)
        rig.player.pause()
        rig.events.send(.interruptionBegan)
        rig.events.send(.interruptionEnded(shouldResume: true))
        XCTAssertEqual(rig.player.status, .paused)
    }

    func testCompletionFromAnEarlierLoadIsIgnored() async {
        let rig = makeRig()
        rig.player.start(item)
        let second = LibraryPlayer.Item(entryID: item.entryID, title: "Two", showTitle: "Show", fileURL: item.fileURL)
        rig.player.start(second)
        rig.engine.isPlaying = true
        rig.engine.finishNaturally(reporting: 1)  // the first load's generation
        await drainMainActor()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(rig.player.item?.title, "Two")
    }

    func testStopClearsEverythingAndReleasesTheSession() throws {
        let rig = makeRig()
        rig.player.start(item)
        rig.player.stop()
        XCTAssertNil(rig.player.item)
        XCTAssertEqual(rig.player.status, .idle)
        XCTAssertEqual(rig.nowPlaying.clears, 1)
        XCTAssertEqual(rig.session.deactivations, 1)
        XCTAssertNotNil(rig.remote.handler, "stop keeps the system command handlers registered")
        XCTAssertFalse(rig.engine.isPlaying)
    }

    func testTimerRefreshesPositionWhilePlaying() async {
        let rig = makeRig(tick: .milliseconds(10))
        rig.player.start(item)
        rig.engine.currentTime = 77
        await waitUntil { rig.player.position == 77 }
        rig.player.pause()
    }

    func testEngineStopGraceClearsWhenPlaybackReturns() {
        let rig = makeRig()
        rig.player.start(item)
        rig.engine.isPlaying = false
        rig.player.refreshPosition()
        rig.engine.isPlaying = true
        rig.player.refreshPosition()
        XCTAssertEqual(rig.player.status, .playing)
    }

    func testStatusWordingNeverDependsOnColor() {
        XCTAssertEqual(LibraryPlayerText.statusLine(for: .playing), "Playing")
        XCTAssertEqual(LibraryPlayerText.statusLine(for: .paused), "Paused")
        XCTAssertEqual(LibraryPlayerText.statusLine(for: .ended), "Finished")
        XCTAssertEqual(LibraryPlayerText.statusLine(for: .failed("x")), "Could not play: x")
        XCTAssertEqual(LibraryPlayerText.rate(1.5), "1.5x")
        XCTAssertEqual(LibraryPlayerText.rate(2), "2x")
    }

    // MARK: Settings

    func testDefaultSpeedAppliesWhenAnItemStartsAndIsClampedToTheEngine() {
        let rig = makeRig()
        rig.player.apply(LibraryPlaybackPreferences(defaultSpeed: 1.25, skipBackSeconds: 15, skipForwardSeconds: 30))
        rig.player.start(item)
        XCTAssertEqual(rig.player.rate, 1.25)
        XCTAssertEqual(rig.engine.rate, 1.25)

        rig.player.apply(LibraryPlaybackPreferences(defaultSpeed: 3, skipBackSeconds: 15, skipForwardSeconds: 30))
        XCTAssertEqual(rig.player.rate, 1.25, "a running item keeps its own speed")
        rig.player.start(item)
        XCTAssertEqual(rig.player.rate, 2, "the player never exceeds what its engine accepts")
    }

    func testWithoutSettingsAStartLeavesTheSpeedAlone() {
        let rig = makeRig()
        rig.player.start(item)
        XCTAssertEqual(rig.player.rate, 1)
    }

    func testSkipLengthsFromSettingsDriveTheButtonsAndCommands() {
        let rig = makeRig()
        rig.player.apply(LibraryPlaybackPreferences(defaultSpeed: 1, skipBackSeconds: 10, skipForwardSeconds: 45))
        rig.player.start(item, at: 100)
        rig.player.skipBack()
        XCTAssertEqual(rig.player.position, 90)
        rig.player.skipForward()
        XCTAssertEqual(rig.player.position, 135)
        XCTAssertEqual(rig.remote.skipIntervals?.back, 10)
        XCTAssertEqual(rig.remote.skipIntervals?.forward, 45)
    }

    // MARK: - Natural finish and auto-pause

    func testTickAutoPauseThenSuccessfulFinishReachesEndedAndCallsOnFinishedOnce() async throws {
        let rig = makeRig(engineStopGrace: .milliseconds(10))
        var finishedCount = 0
        rig.player.onFinished = { _, _ in finishedCount += 1 }
        XCTAssertTrue(rig.player.start(item, at: 0))
        XCTAssertEqual(rig.player.status, .playing)

        rig.engine.isPlaying = false
        rig.player.refreshPosition()
        try? await Task.sleep(for: .milliseconds(15))
        rig.player.refreshPosition()
        XCTAssertEqual(rig.player.status, .paused)

        rig.engine.finishNaturally(successfully: true)
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(rig.player.status, .ended)
        XCTAssertEqual(finishedCount, 1)
    }

    /// A natural finish that must not end the player: after the user paused, after the user sought out of
    /// an auto-pause, and one the engine reports as unsuccessful. Each case checks the player is still
    /// paused and `onFinished` never ran. Was three tests, each waiting 50 ms of real time.
    func testFinishAfterUserPauseDoesNotReachEnded() async throws {
        let cases: [(label: String, grace: Duration, arrange: (Rig) -> Void, successfully: Bool)] = [
            ("finish after a user pause", LibraryPlayer.defaultEngineStopGrace, { rig in
                rig.player.pause()
                XCTAssertEqual(rig.player.status, .paused, "finish after a user pause: the pause took")
            }, true),
            ("finish after a user seek", .zero, { rig in
                rig.engine.isPlaying = false
                rig.player.refreshPosition()
                XCTAssertEqual(rig.player.status, .paused, "finish after a user seek: the engine stop auto-paused")
                rig.player.seek(to: 100)
            }, true),
            ("unsuccessful finish", LibraryPlayer.defaultEngineStopGrace, { _ in }, false)
        ]
        for (label, grace, arrange, successfully) in cases {
            let rig = makeRig(engineStopGrace: grace)
            var finishedCount = 0
            rig.player.onFinished = { _, _ in finishedCount += 1 }
            XCTAssertTrue(rig.player.start(item, at: 0), "\(label): started")
            XCTAssertEqual(rig.player.status, .playing, "\(label): playing")
            arrange(rig)

            rig.engine.finishNaturally(successfully: successfully)
            await drainMainActor()
            XCTAssertEqual(rig.player.status, .paused, "\(label): the player stays paused")
            XCTAssertEqual(finishedCount, 0, "\(label): onFinished never ran")
        }
    }

    func testDuplicateFinishIsIgnored() async throws {
        let rig = makeRig()
        var finishedCount = 0
        rig.player.onFinished = { _, _ in finishedCount += 1 }
        XCTAssertTrue(rig.player.start(item, at: 0))

        rig.engine.finishNaturally(successfully: true)
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(finishedCount, 1)

        rig.engine.finishNaturally(successfully: true)
        await drainMainActor()
        XCTAssertEqual(rig.player.status, .ended)
        XCTAssertEqual(finishedCount, 1)
    }
}
