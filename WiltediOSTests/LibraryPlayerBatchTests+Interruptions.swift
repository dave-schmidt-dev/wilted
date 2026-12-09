import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryPlayerBatchInterruptionTests: XCTestCase {
    private let suite = "library-interruption-batch-tests"
    private var defaults: UserDefaults!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testFailedFirstHeadlineDoesNotStarveReadySecondAndRetriesNextBreak() async {
        let first = interruptionBulletin("headline-failed")
        let second = interruptionBulletin("headline-ready")
        let channel = try! LibraryBulletins(
            alertsEnabled: false, headlinesEnabled: true, headlines: [first, second])
        let rig = makeInterruptionRig(
            channel: channel, defaults: defaults, adBreakSeams: [42.5, 80])
        rig.speaker.declinedBulletinIDs = [first.id]
        await rig.play(at: 42)
        await rig.controller.syncTick()

        rig.crossAdBreak()
        XCTAssertEqual(rig.speaker.spoken, [second.text])
        XCTAssertEqual(rig.speaker.spokenBulletins.map(\.id), [second.id])
        XCTAssertTrue(rig.player.isHoldingForSpeech)
        XCTAssertFalse(rig.engine.isPlaying, "program audio stays held between attempts")

        rig.speaker.completeSpeech()
        XCTAssertTrue(rig.engine.isPlaying)
        rig.speaker.declinedBulletinIDs = []
        rig.crossAdBreak(to: 79.5)
        rig.crossAdBreak(to: 80.25)
        XCTAssertEqual(rig.speaker.spokenBulletins.map(\.id), [second.id, first.id])
    }

    func testRouteLossDuringFailedStartDrainNeverResumesPlayback() async {
        let first = interruptionBulletin("headline-first")
        let second = interruptionBulletin("headline-second")
        let channel = try! LibraryBulletins(
            alertsEnabled: false, headlinesEnabled: true, headlines: [first, second])
        let rig = makeInterruptionRig(channel: channel, defaults: defaults)
        rig.speaker.declinedBulletinIDs = [first.id, second.id]
        rig.speaker.onDecline = { bulletin in
            if bulletin.id == second.id { rig.events.send(.routeLost) }
        }
        await rig.play(at: 42)
        await rig.controller.syncTick()

        rig.crossAdBreak()
        XCTAssertEqual(rig.player.status, .paused)
        XCTAssertFalse(rig.player.isHoldingForSpeech)
        XCTAssertFalse(rig.engine.isPlaying)
        XCTAssertTrue(rig.speaker.spokenBulletins.isEmpty)
    }
}
