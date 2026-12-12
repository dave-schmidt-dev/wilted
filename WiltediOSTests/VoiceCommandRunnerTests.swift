import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class VoiceCommandRunnerTests: XCTestCase {
    private func episode(_ name: String) throws -> VoiceEpisode {
        VoiceEpisode(id: try ItemID(rawValue: name), title: "Title \(name)", showTitle: "Show")
    }

    private func snapshot(playing: Bool? = nil, canMark: Bool = true) throws -> VoiceSnapshot {
        let current = try episode("e1")
        return VoiceSnapshot(
            downloaded: [current, try episode("e2")], knownShowTitles: ["Show"],
            nowPlaying: playing.map { VoiceNowPlaying(episode: current, isPlaying: $0, canMarkCompleted: canMark) })
    }

    func testWithoutATargetItSaysToOpenTheApp() async throws {
        let line = await VoiceCommandRunner.run(.pause, on: nil)
        XCTAssertEqual(line, VoiceCommandRunner.unavailableDialog)
    }

    func testPauseIsPerformedWithoutAskingAndSpeaksThePlannersLine() async throws {
        let target = RecordingTarget(snapshot: try snapshot(playing: true))
        let line = await VoiceCommandRunner.run(.pause, on: target)
        XCTAssertEqual(target.performed, [.pause])
        XCTAssertEqual(line, "Paused.")
    }

    func testNothingPlayingPerformsNothingAndSaysSo() async throws {
        let target = RecordingTarget(snapshot: try snapshot(playing: nil))
        let line = await VoiceCommandRunner.run(.skipForward, on: target)
        XCTAssertEqual(target.performed, [.none])
        XCTAssertEqual(line, "Nothing is playing.")
    }

    /// A question left unanswered recorded nothing (2026-11-18), so the request itself is the decision.
    func testMarkCompletedIsPerformedAtOnceAndNamesTheEpisode() async throws {
        let target = RecordingTarget(snapshot: try snapshot(playing: true))
        let line = await VoiceCommandRunner.run(.markCompleted, on: target)
        XCTAssertEqual(target.performed, [.markCompleted(try ItemID(rawValue: "e1"))])
        XCTAssertEqual(line, "Marked Title e1 completed.")
    }

    func testMarkCompletedThatTheLarderDoesNotOfferPerformsNothing() async throws {
        let target = RecordingTarget(snapshot: try snapshot(playing: true, canMark: false))
        let line = await VoiceCommandRunner.run(.markCompleted, on: target)
        XCTAssertEqual(target.performed, [.none])
        XCTAssertEqual(line, "I can't mark that completed yet.")
    }

    func testAFailedActionIsNeverAnnouncedAsSuccess() async throws {
        let target = RecordingTarget(snapshot: try snapshot(playing: false))
        target.outcome = .failed
        let resumed = await VoiceCommandRunner.run(.resume, on: target)
        XCTAssertEqual(resumed, VoiceCommandRunner.failedDialog)
        let marked = await VoiceCommandRunner.run(.markCompleted, on: target)
        XCTAssertEqual(marked, VoiceCommandRunner.failedDialog)
    }

    func testAQueuedMarkCompletedIsSaidToBeQueuedNotDone() async throws {
        let target = RecordingTarget(snapshot: try snapshot(playing: true))
        target.outcome = .queued
        let line = await VoiceCommandRunner.run(.markCompleted, on: target)
        XCTAssertEqual(line, VoiceCommandRunner.queuedDialog)
    }

    // MARK: - Car audio

    func testCarPlayStartsTheSelectedEpisodeOnceWithoutRepeatingItsTitle() async throws {
        let first = try ItemID(rawValue: "e1")
        let second = try ItemID(rawValue: "e2")
        let requests: [(VoiceCommand, ItemID)] = [
            (.playNext(show: nil), first),
            (.playNext(show: "Show"), first),
            (.playFirst(show: nil), first),
            (.playEpisodeByID(second), second),
        ]
        for (command, expectedID) in requests {
            let target = RecordingTarget(snapshot: try snapshot())
            let line = await VoiceCommandRunner.run(command, on: target, isCarAudioRoute: { true })
            XCTAssertEqual(target.performed, [.play(expectedID)], "\(command) should start the selected episode once")
            XCTAssertEqual(line, "Playing.")
        }
    }

    func testASuccessfulPlayThroughAnOrdinaryOutputNamesTheEpisode() async throws {
        let target = RecordingTarget(snapshot: try snapshot(playing: nil))
        let line = await VoiceCommandRunner.run(
            .playEpisodeByID(try ItemID(rawValue: "e1")), on: target, isCarAudioRoute: { false })
        XCTAssertEqual(target.performed, [.play(try ItemID(rawValue: "e1"))])
        XCTAssertEqual(line, "Playing Title e1.")
    }

    func testEveryOtherReplyKeepsItsLineOnACarOutput() async throws {
        let routeCheck: () -> Bool = {
            XCTFail("route is checked only after a successful play")
            return true
        }
        let playing = RecordingTarget(snapshot: try snapshot(playing: true))
        let asked = await VoiceCommandRunner.run(.whatsPlaying, on: playing, isCarAudioRoute: routeCheck)
        XCTAssertEqual(asked, "Title e1, from Show.", "an information request keeps the explicit title")
        XCTAssertEqual(playing.performed, [.none], "a question performs nothing")

        let paused = RecordingTarget(snapshot: try snapshot(playing: false))
        let resumed = await VoiceCommandRunner.run(.resume, on: paused, isCarAudioRoute: routeCheck)
        XCTAssertEqual(resumed, "Resuming Title e1.", "an explicit resume keeps its full line")
        XCTAssertEqual(paused.performed, [.resume])

        let idle = RecordingTarget(snapshot: try snapshot(playing: nil))
        let nothing = await VoiceCommandRunner.run(.pause, on: idle, isCarAudioRoute: routeCheck)
        XCTAssertEqual(nothing, "Nothing is playing.", "a no-action reply keeps the planner's line")

        let failing = RecordingTarget(snapshot: try snapshot(playing: nil))
        failing.outcome = .failed
        let failed = await VoiceCommandRunner.run(
            .playEpisodeByID(try ItemID(rawValue: "e1")), on: failing, isCarAudioRoute: routeCheck)
        XCTAssertEqual(failed, VoiceCommandRunner.failedDialog, "a failed play is never announced as success")
        XCTAssertEqual(failing.performed, [.play(try ItemID(rawValue: "e1"))])

        let queued = RecordingTarget(snapshot: try snapshot(playing: nil))
        queued.outcome = .queued
        let waiting = await VoiceCommandRunner.run(
            .playEpisodeByID(try ItemID(rawValue: "e1")), on: queued, isCarAudioRoute: routeCheck)
        XCTAssertEqual(waiting, VoiceCommandRunner.queuedDialog, "a queued outcome is not announced as playing")
    }
}
