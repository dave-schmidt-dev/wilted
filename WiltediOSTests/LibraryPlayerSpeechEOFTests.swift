import AVFoundation
import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryPlayerSpeechEOFTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = "library-speech-eof-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testNaturalEOFWaitsForTheLastHeadlineAndDuplicateEOFFinishesOnce() async throws {
        let channel = twoHeadlineChannel()
        let rig = makeInterruptionRig(channel: channel, defaults: defaults)
        var autoplayDecisions: [Bool] = []
        rig.player.onFinished = { _, autoplay in autoplayDecisions.append(autoplay) }
        await startHeadline(rig)
        let heldRun = try XCTUnwrap(rig.player.speechHeldRunID)

        rig.engine.finishNaturally(reportingRun: heldRun)
        await waitUntil { rig.player.deferredSpeechEOF != nil }
        rig.engine.finishNaturally(reportingRun: heldRun)
        await drainMainActor()

        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        XCTAssertEqual(autoplayDecisions.count, 0)

        rig.speaker.completeSpeech()
        XCTAssertEqual(rig.speaker.spokenBulletins.map(\.id), ["headline-1", "headline-2"])
        XCTAssertTrue(rig.player.isHoldingForSpeech, "the hold lasts through the last headline")
        XCTAssertEqual(autoplayDecisions.count, 0)

        rig.speaker.completeSpeech()
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(autoplayDecisions, [true])
        XCTAssertFalse(rig.engine.isPlaying)
    }

    func testExplicitPauseAfterAcceptedSpeechEOFPreservesEndWithoutAutoplay() async throws {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        var autoplayDecisions: [Bool] = []
        rig.player.onFinished = { _, autoplay in autoplayDecisions.append(autoplay) }
        await startHeadline(rig)
        try await acceptSpeechEOF(rig)

        rig.player.pause()

        XCTAssertEqual(rig.player.status, .ended)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(autoplayDecisions, [false])
    }

    func testRouteLossAfterAcceptedSpeechEOFPreservesEndWithoutAutoplay() async throws {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        var autoplayDecisions: [Bool] = []
        rig.player.onFinished = { _, autoplay in autoplayDecisions.append(autoplay) }
        await startHeadline(rig)
        try await acceptSpeechEOF(rig)

        rig.events.send(.routeLost)

        XCTAssertEqual(rig.player.status, .ended)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertEqual(autoplayDecisions, [false])
    }

    func testSeekInvalidatesDeferredEOFAndNewRunCanComplete() async throws {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        var finishes = 0
        rig.player.onFinished = { _, _ in finishes += 1 }
        await startHeadline(rig)
        let heldRun = try await acceptSpeechEOF(rig)

        rig.player.seek(to: 80)
        XCTAssertNil(rig.player.deferredSpeechEOF)
        XCTAssertEqual(rig.player.position, 80)
        XCTAssertEqual(rig.player.status, .playing)

        rig.engine.finishNaturally(reportingRun: heldRun)
        await drainMainActor()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(finishes, 0)

        rig.engine.finishNaturally()
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testRestartInvalidatesDeferredEOFAndFreshRunCanComplete() async throws {
        let rig = makeInterruptionRig(channel: headlineChannel(), defaults: defaults)
        var finishes = 0
        rig.player.onFinished = { _, _ in finishes += 1 }
        await startHeadline(rig)
        let heldRun = try await acceptSpeechEOF(rig)

        XCTAssertTrue(rig.player.start(rig.item, at: 10))
        XCTAssertNil(rig.player.deferredSpeechEOF)
        XCTAssertEqual(rig.player.status, .playing)

        rig.engine.finishNaturally(reportingRun: heldRun)
        await drainMainActor()
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertEqual(finishes, 0)

        rig.engine.finishNaturally()
        await waitUntil { rig.player.status == .ended }
        XCTAssertEqual(finishes, 1)
    }

    func testLiveDecoderPrematureEOFCannotBeConsumedByHeldBulletinRun() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("speech-eof-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let file = try makeSilentWAV(in: scratch, named: "speech-live.wav", seconds: 100)
        let monotonic = TestMonotonicClock()
        let wallClock = InterruptionTestClock()
        let engine = LibraryAudioEngine(monotonicNow: { monotonic.now })
        let speaker = StubSpeaker()
        let player = LibraryPlayer(
            engine: engine, session: InterruptionSession(), nowPlaying: InterruptionNowPlaying(),
            remoteCommands: InterruptionRemote(), sessionEvents: InterruptionEvents(), tickInterval: .seconds(3600))
        let revision = try RevisionID(rawValue: "rev-1")
        let controller = LibraryInterruptionController(
            player: player,
            dependencies: .init(
                speaker: speaker,
                preferences: LibraryInterruptionPreferences(defaults: defaults),
                fetchBulletins: { headlineChannel() },
                makeMonitor: { _ in StubMonitor() },
                location: LibraryLocationProvider(manager: InterruptionLocationManager()),
                adBreakSeams: { _, _ in [42.5] },
                revision: { _ in revision },
                now: { wallClock.now },
                isForeground: { true },
                sleep: { _ in try await Task.sleep(for: .seconds(3600)) }))

        var finishes = 0
        player.onFinished = { _, _ in finishes += 1 }
        let liveItem = LibraryPlayer.Item(
            entryID: try ItemID(rawValue: "live-speech-entry"), title: "Episode", showTitle: "Show", fileURL: file)
        XCTAssertTrue(player.start(liveItem, at: 42))
        await waitUntil { controller.hasRevision }
        player.position = 42
        await controller.syncTick()

        monotonic.advance(0.75)
        wallClock.advance(0.75)
        try XCTUnwrap(engine.decoderForTesting).currentTime = 42.75
        player.position = 42.75
        XCTAssertTrue(player.isHoldingForSpeech)

        let heldDecoder = try XCTUnwrap(engine.decoderForTesting)
        monotonic.advance(180)
        heldDecoder.stop()
        heldDecoder.currentTime = 0
        try XCTUnwrap(heldDecoder.delegate).audioPlayerDidFinishPlaying?(heldDecoder, successfully: true)
        await drainMainActor()

        XCTAssertTrue(player.isHoldingForSpeech)
        XCTAssertNil(player.deferredSpeechEOF)
        XCTAssertEqual(player.position, 42.75, accuracy: 0.25)
        XCTAssertEqual(finishes, 0)

        speaker.completeSpeech()
        await drainMainActor()
        XCTAssertFalse(player.isHoldingForSpeech)
        XCTAssertEqual(player.status, .playing)
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(player.position, 42.75, accuracy: 0.25)
        XCTAssertEqual(finishes, 0)
        player.stop()
    }

    private func twoHeadlineChannel() -> LibraryBulletins {
        try! LibraryBulletins(
            alertsEnabled: false, headlinesEnabled: true,
            headlines: [interruptionBulletin("headline-1"), interruptionBulletin("headline-2")])
    }

    private func startHeadline(_ rig: InterruptionRig) async {
        await rig.play(at: 42)
        await rig.controller.syncTick()
        rig.crossAdBreak(to: 42.75)
        XCTAssertTrue(rig.player.isHoldingForSpeech)
    }

    @discardableResult
    private func acceptSpeechEOF(_ rig: InterruptionRig) async throws -> UInt64 {
        let heldRun = try XCTUnwrap(rig.player.speechHeldRunID)
        rig.engine.finishNaturally(reportingRun: heldRun)
        await waitUntil { rig.player.deferredSpeechEOF != nil }
        XCTAssertEqual(rig.player.status, .playing)
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        return heldRun
    }

    private func waitUntil(
        _ condition: @escaping @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

}
