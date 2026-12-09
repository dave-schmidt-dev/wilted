import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

@MainActor
extension PlaybackControllerTests {
    func testSpeechThatCannotStartRequeuesTheWholeBatchForTheNextBreak() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.speaker.canStart = false
        try rig.controller.play()
        rig.backend.currentTime = 4

        rig.controller.deliverBulletin(try bulletin("one", at: rig.wall.now))
        rig.controller.deliverBulletin(try bulletin("two", at: rig.wall.now.addingTimeInterval(1)))
        rig.controller.adBreakReached()
        XCTAssertTrue(rig.backend.isPlaying, "playback carries on")
        XCTAssertEqual(rig.backend.currentTime, 4, accuracy: 0.0001)
        XCTAssertNil(rig.controller.speakingBulletin)
        XCTAssertTrue(rig.controller.isPlaying)
        XCTAssertEqual(rig.controller.interruptions?.reducer.pending.map(\.id), ["one", "two"])

        rig.speaker.canStart = true
        rig.controller.adBreakReached()
        XCTAssertEqual(rig.speaker.spoken, ["Bulletin one."])
        rig.speaker.finishSpeaking()
        XCTAssertEqual(rig.speaker.spoken, ["Bulletin one.", "Bulletin two."])
        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying)
    }

    func testFailedFirstBulletinDoesNotStarveReadySecondAndRetriesNextBreak() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = 4
        let first = try bulletin("first", at: rig.wall.now)
        let second = try bulletin("second", at: rig.wall.now.addingTimeInterval(1))
        rig.speaker.declinedText = first.text
        rig.controller.deliverBulletin(first)
        rig.controller.deliverBulletin(second)
        let playCount = rig.backend.playCount

        XCTAssertTrue(rig.controller.adBreakReached())
        XCTAssertEqual(rig.speaker.spoken, [second.text])
        XCTAssertEqual(rig.controller.speakingBulletin?.id, second.id)
        XCTAssertFalse(rig.backend.isPlaying, "program audio stays held between attempts")
        XCTAssertEqual(rig.backend.playCount, playCount)

        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.controller.interruptions?.reducer.pending.map(\.id), [first.id])
        rig.speaker.declinedText = nil
        XCTAssertTrue(rig.controller.adBreakReached())
        XCTAssertEqual(rig.speaker.spoken, [second.text, first.text])
        rig.speaker.finishSpeaking()
        XCTAssertTrue(rig.backend.isPlaying)
    }

    func testRepeatedSynchronousSpeechStartFailuresDrainWithoutRecursion() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.speaker.canStart = false
        try rig.controller.play()
        let items = try (0..<256).map {
            try bulletin(String(format: "alert-%03d", $0), at: rig.wall.now.addingTimeInterval(Double($0)))
        }
        for item in items { rig.controller.deliverBulletin(item) }
        let playCount = rig.backend.playCount
        var playCountsDuringFailure: [Int] = []
        var playbackDuringFailure: [Bool] = []
        rig.speaker.onAttempt = {
            playCountsDuringFailure.append(rig.backend.playCount)
            playbackDuringFailure.append(rig.backend.isPlaying)
        }

        XCTAssertFalse(rig.controller.adBreakReached())
        XCTAssertTrue(rig.speaker.spoken.isEmpty)
        XCTAssertEqual(playCountsDuringFailure, Array(repeating: playCount, count: items.count),
                       "program playback does not restart between failed candidates")
        XCTAssertEqual(playbackDuringFailure, Array(repeating: false, count: items.count))
        XCTAssertEqual(rig.controller.interruptions?.reducer.pending.count, items.count)
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.playCount, playCount + 1, "playback resumes once after draining the batch")
    }

    func testRouteLossDuringFailedStartDrainNeverResumesPlayback() async throws {
        let rig = try await interruptionRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        let first = try bulletin("first", at: rig.wall.now)
        let second = try bulletin("second", at: rig.wall.now.addingTimeInterval(1))
        rig.speaker.declinedTexts = [first.text, second.text]
        rig.speaker.onDecline = { text in
            guard text == second.text else { return }
            rig.route.route = nil
            rig.route.changed?()
        }
        rig.controller.deliverBulletin(first)
        rig.controller.deliverBulletin(second)
        let playCount = rig.backend.playCount

        XCTAssertFalse(rig.controller.adBreakReached())
        XCTAssertFalse(rig.backend.isPlaying)
        XCTAssertEqual(rig.backend.playCount, playCount)
        XCTAssertTrue(rig.speaker.spoken.isEmpty)
        XCTAssertNil(rig.controller.speakingBulletin)
        XCTAssertEqual(rig.controller.interruptions?.reducer.pending.map(\.id), [first.id])
    }
    func testSpeechThatNeverEndsIsTimedOutAndPlaybackResumes() async throws {
        let rig = try await interruptionRig(firesWatchdog: true)
        defer { try? FileManager.default.removeItem(at: rig.root) }
        try rig.controller.play()
        rig.backend.currentTime = 9
        rig.controller.deliverBulletin(try bulletin("tornado", at: rig.wall.now))
        rig.controller.adBreakReached()

        await waitUntil { rig.backend.isPlaying }
        XCTAssertTrue(rig.backend.isPlaying)
        XCTAssertEqual(rig.speaker.stopCount, 1, "the stuck speaker is stopped")
        XCTAssertNil(rig.controller.speakingBulletin)
    }
}
