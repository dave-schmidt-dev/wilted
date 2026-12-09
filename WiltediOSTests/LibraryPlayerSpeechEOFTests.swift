import Foundation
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

    private func drainMainActor() async {
        await Task { @MainActor in }.value
    }
}
