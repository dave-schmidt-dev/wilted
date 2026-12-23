import Darwin
import Foundation
import XCTest
@testable import WiltedMac

/// Quits, relaunches and unreadable state around a prepare run.
@MainActor
final class WiltedCloudPrepareReviewTests: XCTestCase {
    private let id1 = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
    private let id2 = "1b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"

    private struct Rig {
        let directory: URL
        let clock = PrepareTestClock()
        let host = PrepareTestHost()
        let launcher: PrepareFakeLauncher
        var ledger: WiltedCloudSpendLedger { WiltedCloudSpendLedger(directory: directory) }

        func tracker(
            caps: WiltedCloudSpendCaps = .defaults,
            sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in }
        ) -> WiltedCloudPrepareTracker {
            let clock = clock
            return WiltedCloudPrepareTracker(
                directory: directory, host: host.host(), caps: caps, launcher: launcher,
                now: { clock.now }, sleep: sleep)
        }

        func entries() async throws -> [WiltedCloudSpendEntry] {
            try await ledger.entries(now: clock.now).filter(\.isPrepare)
        }

        func entry() async throws -> WiltedCloudSpendEntry {
            let all = try await entries()
            return try XCTUnwrap(all.first)
        }
    }

    private func rig(_ name: String, answer: @escaping @Sendable () -> Data) -> Rig {
        let directory = wiltedTemporaryDirectory(name)
        return Rig(directory: directory, launcher: PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in answer() }))
    }

    private func execution() -> [String: Any] {
        executionRow(
            name: "exec-a", start: prepareBase.addingTimeInterval(10), end: prepareBase.addingTimeInterval(30))
    }

    // 1
    func testAStaleRefusalFileAfterARepeatNeverReleasesTheReservation() async throws {
        let rig = rig("review-stale-answer") { unknownStartAnswer() }
        let first = rig.tracker()
        await first.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        rig.clock.advance(30)
        await first.poll()
        XCTAssertEqual(rig.launcher.launchCount, 2)
        await first.stop()
        rig.launcher.plantResult(failedStartAnswer("cloud-store-unavailable"), requestID: id1)
        let next = rig.tracker()
        await next.poll()
        let entry = try await rig.entry()
        XCTAssertEqual(entry.startState, "uncertain")
        XCTAssertFalse(entry.isSettled)
        XCTAssertFalse(rig.host.reports.contains { if case .failed = $0.2 { return true } else { return false } })
        await next.stop()
    }

    // 2
    func testARelaunchWaitsOutTheEarlierStartsDeadline() async throws {
        let rig = rig("review-restart-wait") { unknownStartAnswer() }
        let first = rig.tracker()
        await first.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        await first.stop()
        rig.clock.advance(119)
        let next = rig.tracker()
        await next.poll()
        XCTAssertEqual(rig.launcher.launchCount, 1, "the worker's start may still be running")
        rig.clock.advance(1)
        await next.poll()
        XCTAssertEqual(rig.launcher.launchCount, 2)
        await next.stop()

        _ = try await rig.ledger.updatePrepare(requestID: id1, now: rig.clock.now) { $0.lastStartAttemptAt = nil }
        let third = rig.tracker()
        await third.poll()
        XCTAssertEqual(rig.launcher.launchCount, 3, "an entry with no saved time is due now")
        await third.stop()
    }

    // 3
    func testAQuitBetweenSettlingAndClosingAFailureStillDeliversIt() async throws {
        let rig = rig("review-quit-failing") { startedAnswer("exec-a") }
        let first = rig.tracker()
        await first.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let failed = checkResponse([id1: failedRun("dns_failed", executions: [execution()])])
        rig.host.setWorker { _ in failed }
        let gate = PrepareTestGate()
        rig.host.setHandOverGate(gate)
        let hung = Task { await first.poll() }
        await gate.entered()
        let interrupted = try await rig.entry()
        XCTAssertEqual(interrupted.failing, "dns_failed")
        XCTAssertEqual(interrupted.failingRoute, "uploadPath")
        XCTAssertTrue(interrupted.isSettled)
        XCTAssertTrue(interrupted.isOpenPrepare)

        rig.host.setHandOverGate(nil)
        rig.host.setWorker { _ in
            XCTFail("a failure being closed is not checked again")
            throw NSError(domain: "unexpected", code: 1)
        }
        let next = rig.tracker()
        await next.poll()
        XCTAssertEqual(rig.host.handOvers.map(\.2), [.uploadPath, .uploadPath])
        let closed = try await rig.entry()
        XCTAssertEqual(closed.failure, "dns_failed")
        XCTAssertNil(closed.failing)
        XCTAssertFalse(closed.isOpenPrepare)
        await gate.open()
        await hung.value
        await first.stop()
        await next.stop()
    }

    func testADiscardWinsOverAFailureStillBeingClosed() async throws {
        let rig = rig("review-failing-discard") { startedAnswer("exec-a") }
        let tracker = rig.tracker()
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        _ = try await rig.ledger.updatePrepare(requestID: id1, now: rig.clock.now) { $0.failing = "dns_failed" }
        rig.host.setWorker { _ in discardAnswer(ok: true) }
        await tracker.discard(requestID: id1)
        await tracker.poll()
        let entry = try await rig.entry()
        XCTAssertNil(entry.failing)
        XCTAssertNil(entry.failure)
        XCTAssertFalse(entry.isOpenPrepare)
        XCTAssertTrue(rig.host.handOvers.isEmpty)
        await tracker.stop()
    }

    // 4
    func testARunThatRanButListsNoExecutionSettlesAtTheWorstCase() async throws {
        let rig = rig("review-no-rows") { unknownStartAnswer() }
        let tracker = rig.tracker()
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let finished = checkResponse([id1: finishedRun(executions: [])])
        rig.host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check": return finished
            case "cloud-collect": return collectAnswer(ok: true, bytes: 100)
            default: return discardAnswer(ok: true)
            }
        }
        await tracker.poll()
        let entry = try await rig.entry()
        XCTAssertEqual(entry.saved, true)
        XCTAssertEqual(try XCTUnwrap(entry.settledUSD), entry.worstCaseUSD, accuracy: 1e-12)
        await tracker.stop()
    }

    // 5
    func testUnknownExecutionsSettleEveryNamedRunAndEveryUnansweredRequest() async throws {
        let rig = rig("review-unknown-runs") { unknownStartAnswer() }
        _ = try await rig.ledger.reservePrepare(
            episodeID: "ep", requestID: id1, statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: rig.clock.now)
        _ = try await rig.ledger.updatePrepare(requestID: id1, now: rig.clock.now) {
            $0.executionNames = ["one", "two", "three"]
        }
        let value = try await rig.ledger.settlePrepare(
            requestID: id1, executions: nil, usage: nil, unansweredRequests: 4, now: rig.clock.now)
        let entry = try XCTUnwrap(value)
        let seconds = 3 * Double(entry.prepareTimeoutSeconds)
        let model = 4 * WiltedCloudPreparePricing.modelRequestWorstCaseUSD(
            reservedAudioSeconds: entry.prepareReservedSeconds)
        XCTAssertEqual(try XCTUnwrap(entry.seconds), seconds, accuracy: 0.001)
        XCTAssertEqual(
            try XCTUnwrap(entry.settledUSD),
            seconds * WiltedCloudPricing.usdPerExecutionSecond + model, accuracy: 1e-12)
        XCTAssertGreaterThan(try XCTUnwrap(entry.settledUSD), entry.worstCaseUSD)
    }

    // 8
    func testAnUnreadableLedgerKeepsPollingAndStillReadsLeftoverAnswers() async throws {
        let rig = rig("review-unreadable-ledger") { unknownStartAnswer() }
        let first = rig.tracker()
        await first.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        await first.stop()
        var planted = try XCTUnwrap(WiltedCloudPrepareJSON.object(startedAnswer("exec-planted")))
        planted["requestID"] = id1
        rig.launcher.plantResult(prepareJSON(planted), requestID: id1)
        let finished = checkResponse([id1: finishedRun(executions: [execution()])])
        rig.host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check": return finished
            case "cloud-collect": return collectAnswer(ok: true, bytes: 100)
            default: return discardAnswer(ok: true)
            }
        }
        let path = rig.directory.appendingPathComponent(WiltedCloudSpendLedger.fileName).path
        XCTAssertEqual(Darwin.chmod(path, 0), 0)
        let sleeps = PrepareTestCounter()
        let next = rig.tracker(sleep: { _ in
            let call = sleeps.next()
            if call == 1 { _ = Darwin.chmod(path, 0o600) }
            if call > 10 { throw CancellationError() }
        })
        await next.beginPolling()
        let loop = await next.pollingLoopTask
        await loop?.value
        _ = Darwin.chmod(path, 0o600)
        let entry = try await rig.entry()
        XCTAssertEqual(entry.saved, true)
        XCTAssertTrue(entry.executionNames?.contains("exec-planted") == true)
        await next.stop()
    }

    // 9
    func testAReservedEntryThatCannotBeBuiltIsReleased() async throws {
        let rig = rig("review-reserved-throws") { startedAnswer("exec-a") }
        _ = try await rig.ledger.reservePrepare(
            episodeID: "ep", requestID: id1, statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: rig.clock.now)
        rig.host.setMakeStartThrows(true)
        let tracker = rig.tracker()
        await tracker.poll()
        let entries = try await rig.entries()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(rig.host.reports.map(\.2), [.failed(code: "start-failed")])
        await tracker.stop()
    }

    func testAReservedEntryThatNeedsMoreThanTheLimitAllowsIsTakenOver() async throws {
        let rig = rig("review-reserved-limit") { startedAnswer("exec-a") }
        _ = try await rig.ledger.reservePrepare(
            episodeID: "ep", requestID: id1, statedAudioSeconds: 600, modelRequests: 1,
            caps: .defaults, now: rig.clock.now)
        rig.host.setModelRequests(3)
        let tracker = rig.tracker(caps: WiltedCloudSpendCaps(perThirtyDaysUSD: 0.000_001))
        await tracker.poll()
        let entries = try await rig.entries()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertEqual(rig.host.handOvers.map(\.2), [.limitTakeover])
        XCTAssertEqual(rig.launcher.launchCount, 0)
        await tracker.stop()
    }

    func testAStartDiscardedDuringThePollIsNotActedOnFromTheOldCopy() async throws {
        let rig = rig("review-stale-copy") { unknownStartAnswer() }
        let tracker = rig.tracker()
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        await tracker.start(episodeID: "ep2", requestID: id2, statedSeconds: 600)
        rig.clock.advance(24 * 60 * 60)
        let (first, second) = (id1, id2)
        rig.host.setOnReport { requestID, state in
            guard requestID == first, case .failed = state else { return }
            await tracker.discard(requestID: second)
        }
        await tracker.poll()
        rig.host.setOnReport(nil)
        let other = try await rig.entries().first { $0.requestID == second }
        XCTAssertEqual(other?.discard, true)
        XCTAssertNil(other?.failure)
        XCTAssertFalse(rig.host.reports.contains {
            $0.1 == second && $0.2 == .failed(code: "start-unknown")
        })
        let raised = try await rig.ledger.raisePrepareModelRequests(
            requestID: second, to: 3, caps: .defaults, now: rig.clock.now)
        XCTAssertFalse(raised, "a discarded entry takes no more money")
        await tracker.stop()
    }

    // 10
    func testAnUnusableResultFailsInsteadOfBeingDownloadedAgain() async throws {
        let rig = rig("review-unusable") { startedAnswer("exec-a") }
        let tracker = rig.tracker()
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        rig.host.setSaveOutcome(.unusable)
        let finished = checkResponse([id1: finishedRun(executions: [execution()])])
        let written = PrepareTestCounter()
        let marker = rig.directory.appendingPathComponent("collected-path")
        rig.host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check": return finished
            case "cloud-collect":
                _ = written.next()
                let output = request["outputPath"] as? String ?? ""
                try Data("audio".utf8).write(to: URL(fileURLWithPath: output))
                try Data(output.utf8).write(to: marker)
                return collectAnswer(ok: true, bytes: 100)
            default: return discardAnswer(ok: true)
            }
        }
        await tracker.poll()
        await tracker.poll()
        XCTAssertEqual(written.count, 1)
        let entry = try await rig.entry()
        XCTAssertEqual(entry.failure, "cloud-result-invalid")
        XCTAssertFalse(entry.isOpenPrepare)
        let output = try String(contentsOf: marker, encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output))
        XCTAssertTrue(rig.host.reports.contains { $0.2 == .failed(code: "cloud-result-invalid") })
        await tracker.stop()
    }
}
