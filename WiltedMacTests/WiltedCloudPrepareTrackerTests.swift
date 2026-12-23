import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedCloudPrepareTrackerTests: XCTestCase {
    private let id1 = "0b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
    private let id2 = "1b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"
    private let id3 = "2b1f6c1e-3a52-4c64-9d3a-0a1b2c3d4e5f"

    private func makeTracker(
        _ directory: URL, _ host: PrepareTestHost, _ launcher: PrepareFakeLauncher,
        _ clock: PrepareTestClock, caps: WiltedCloudSpendCaps = .defaults
    ) -> WiltedCloudPrepareTracker {
        WiltedCloudPrepareTracker(
            directory: directory, host: host.host(), caps: caps, launcher: launcher,
            now: { clock.now }, sleep: { _ in }, pollInterval: 30)
    }

    private func entries(_ directory: URL, _ clock: PrepareTestClock) async -> [WiltedCloudSpendEntry] {
        ((try? await WiltedCloudSpendLedger(directory: directory).entries(now: clock.now)) ?? [])
            .filter { $0.isPrepare }
    }

    private func firstEntry(
        _ directory: URL, _ clock: PrepareTestClock,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws -> WiltedCloudSpendEntry {
        let all = await entries(directory, clock)
        return try XCTUnwrap(all.first, file: file, line: line)
    }

    // MARK: Relaunch and collection

    func testThreeRunsStartedBeforeQuitAllCollectAfterRelaunchWithNoCancelAndThreeSettledEntries() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-three-relaunch")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { id, _ in
            startedAnswer("wilted-prepare-\(id.prefix(8))")
        }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        for (index, id) in [id1, id2, id3].enumerated() {
            await tracker.start(episodeID: "ep-\(index)", requestID: id, statedSeconds: 600)
        }
        XCTAssertEqual(launcher.launchCount, 3)
        let before = await entries(directory, clock)
        XCTAssertEqual(before.count, 3)
        XCTAssertTrue(before.allSatisfy { $0.isOpenPrepare && $0.startState == "started" })
        await tracker.stop()

        let started = prepareBase.addingTimeInterval(10)
        let ended = prepareBase.addingTimeInterval(30)
        host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check":
                let ids = request["requestIDs"] as? [String] ?? []
                var runs: [String: [String: Any]] = [:]
                for id in ids {
                    runs[id] = finishedRun(
                        executions: [executionRow(name: "exec-\(id.prefix(8))", start: started, end: ended)],
                        usage: [["purpose": "ads", "promptTokens": 100, "answerTokens": 10, "thinkingTokens": 0]],
                        unanswered: 0)
                }
                return checkResponse(runs)
            case "cloud-collect":
                return collectAnswer(ok: true, bytes: 1_000)
            case "cloud-discard":
                let id = request["requestID"] as? String ?? ""
                return discardAnswer(ok: true, executions: [
                    executionRow(name: "exec-\(id.prefix(8))", start: started, end: ended),
                ])
            default:
                throw NSError(domain: "unexpected", code: 1)
            }
        }
        let relaunched = makeTracker(directory, host, PrepareFakeLauncher(root: directory, answers: answers), clock)
        await relaunched.poll()

        let after = await entries(directory, clock)
        XCTAssertEqual(after.count, 3)
        XCTAssertTrue(after.allSatisfy { $0.isSettled && $0.saved == true && $0.failure == nil })
        XCTAssertTrue(after.allSatisfy { !$0.isOpenPrepare })
        XCTAssertTrue(after.allSatisfy { ($0.settledUSD ?? 0) > 100 * WiltedCloudPricing.usdPerExecutionSecond })
        let operations = host.workerRequests.compactMap { $0["operation"] as? String }
        XCTAssertEqual(operations.filter { $0 == "cloud-check" }.count, 1, "one check covers all three")
        XCTAssertEqual(operations.filter { $0 == "cloud-collect" }.count, 3)
        XCTAssertEqual(operations.filter { $0 == "cloud-discard" }.count, 3)
        XCTAssertFalse(operations.contains { $0.contains("cancel") || $0 == "cloud-reconcile" })
        XCTAssertEqual(launcher.launchCount, 3, "relaunch starts no run again")
        let ready = host.reports.filter {
            if case .ready = $0.2 { return true }
            return false
        }
        XCTAssertEqual(ready.count, 3)
        await relaunched.stop()
    }

    func testUnreadableListFor24HoursFailsWithRetryKeepsReservationAndStartsNothing() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-unreadable")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { _, _ in startedAnswer("wilted-prepare-old") }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let initial = try await firstEntry(directory, clock)
        let worst = initial.worstCaseUSD
        clock.advance(10)
        host.setWorker { _ in throw NSError(domain: "worker", code: 1) }
        await tracker.poll()
        clock.advance(24 * 60 * 60 - 1)
        await tracker.poll()
        let beforeDay = await entries(directory, clock).first
        XCTAssertNil(beforeDay?.failure, "before 24 h nothing changes")
        clock.advance(1)
        await tracker.poll()
        let entry = try await firstEntry(directory, clock)
        XCTAssertEqual(entry.failure, "cloud-unreachable")
        XCTAssertTrue(entry.isSettled)
        XCTAssertEqual(try XCTUnwrap(entry.settledUSD), worst, accuracy: 1e-12)
        let totals = try await WiltedCloudSpendLedger(directory: directory).totals(now: clock.now)
        XCTAssertEqual(totals.rolling, worst, accuracy: 1e-12, "the reservation stays counted")
        XCTAssertEqual(launcher.launchCount, 1, "nothing more is started")
        XCTAssertEqual(host.saveCalls.count, 0)
        XCTAssertTrue(host.reports.contains {
            if case .failed(let code) = $0.2 { return code == "cloud-unreachable" }
            return false
        })
        await tracker.stop()
    }

    func testLostReplyCollectsOnceAndOneEntryIncludesBothExecutionsTimes() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-lost-reply")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { _, _ in unknownStartAnswer() }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let firstStart = try await firstEntry(directory, clock)
        XCTAssertEqual(firstStart.startState, "uncertain")
        clock.advance(1)

        let firstStartTime = prepareBase.addingTimeInterval(10)
        let firstEnd = prepareBase.addingTimeInterval(30)
        let secondStart = prepareBase.addingTimeInterval(12)
        let secondEnd = prepareBase.addingTimeInterval(22)
        host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check":
                return checkResponse([id1: finishedRun(
                    executions: [
                        executionRow(name: "wilted-prepare-one", start: firstStartTime, end: firstEnd),
                        executionRow(name: "wilted-prepare-two", start: secondStart, end: secondEnd),
                    ], usage: [["purpose": "ads", "promptTokens": 1_000,
                                "answerTokens": 100, "thinkingTokens": 50]], unanswered: 0)])
            case "cloud-collect":
                return collectAnswer(ok: true, bytes: 2_000)
            case "cloud-discard":
                return discardAnswer(ok: true, executions: [
                    executionRow(name: "wilted-prepare-one", start: firstStartTime, end: firstEnd),
                    executionRow(name: "wilted-prepare-two", start: secondStart, end: secondEnd),
                ])
            default:
                throw NSError(domain: "unexpected", code: 1)
            }
        }
        await tracker.poll()
        let entry = try await firstEntry(directory, clock)
        XCTAssertEqual(try XCTUnwrap(entry.seconds), 30, accuracy: 0.001, "both executions' times count")
        XCTAssertEqual(Set(entry.executionNames ?? []), ["wilted-prepare-one", "wilted-prepare-two"])
        let billed = 1_000.0 / 1_000_000 * 1.50 + 150.0 / 1_000_000 * 7.50
        let expected = 30 * WiltedCloudPricing.usdPerExecutionSecond + billed
            + 2_000.0 / 1_073_741_824 * 0.12
        XCTAssertEqual(try XCTUnwrap(entry.settledUSD), expected, accuracy: 1e-12)
        let operations = host.workerRequests.compactMap { $0["operation"] as? String }
        XCTAssertEqual(operations.filter { $0 == "cloud-collect" }.count, 1, "one render/collect only")
        XCTAssertEqual(host.saveCalls.count, 1)
        XCTAssertEqual(launcher.launchCount, 1, "not yet due for an uncertain retry at 1 s")
        await tracker.stop()
    }

    func testSkipFollowedByQuitDiscardsTheRunAtTheNextLaunch() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-skip-quit")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { _, _ in startedAnswer("wilted-prepare-running") }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        host.setWorker { _ in discardAnswer(ok: false) }
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        await tracker.discard(requestID: id1)
        let marked = try await firstEntry(directory, clock)
        XCTAssertEqual(marked.discard, true, "discard marks the entry first and survives a quit")
        XCTAssertTrue(marked.isOpenPrepare)
        XCTAssertEqual(host.reports.filter {
            if case .discarded = $0.2 { return true }
            return false
        }.count, 0)
        await tracker.stop()

        let start = prepareBase.addingTimeInterval(10)
        let end = prepareBase.addingTimeInterval(30)
        host.setWorker { request in
            if request["operation"] as? String == "cloud-discard" {
                return discardAnswer(ok: true, executions: [
                    executionRow(name: "wilted-prepare-running", start: start, end: end),
                ])
            }
            throw NSError(domain: "unexpected", code: 1)
        }
        let relaunched = makeTracker(directory, host, PrepareFakeLauncher(root: directory, answers: answers), clock)
        await relaunched.poll()
        let discarded = try await firstEntry(directory, clock)
        XCTAssertEqual(discarded.discard, true)
        XCTAssertTrue(discarded.isSettled)
        XCTAssertNil(discarded.failure)
        XCTAssertFalse(discarded.isOpenPrepare)
        XCTAssertEqual(launcher.launchCount, 1, "a discarded run is never started again")
        let operations = host.workerRequests.compactMap { $0["operation"] as? String }
        XCTAssertEqual(operations.filter { $0 == "cloud-discard" }.count, 2)
        XCTAssertEqual(host.reports.filter {
            if case .discarded = $0.2 { return true }
            return false
        }.count, 1)
        await relaunched.stop()
    }

    func testThirdDownloadStartsOnlyAfterATransferReservationIsAdmitted() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-third-download")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { _, _ in startedAnswer("wilted-prepare-a") }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let initial = try await firstEntry(directory, clock)
        let initialWorst = initial.worstCaseUSD
        let reserved = WiltedCloudPreparePricing.reservedAudioSeconds(statedAudioSeconds: 600)
        let extra = WiltedCloudPreparePricing.transferUSD(
            bytes: Double(WiltedCloudPreparePricing.largestFileBytes(reservedAudioSeconds: reserved)))
        let attempts = PrepareTestCounter()
        let start = prepareBase.addingTimeInterval(10)
        let end = prepareBase.addingTimeInterval(30)
        host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check":
                return checkResponse([id1: finishedRun(
                    executions: [executionRow(name: "exec-a", start: start, end: end)],
                    usage: [], unanswered: 0)])
            case "cloud-collect":
                let attempt = attempts.next()
                return attempt <= 2
                    ? collectAnswer(ok: false, bytes: 10)
                    : collectAnswer(ok: true, bytes: 500)
            case "cloud-discard":
                return discardAnswer(ok: true, executions: [
                    executionRow(name: "exec-a", start: start, end: end),
                ])
            default:
                throw NSError(domain: "unexpected", code: 1)
            }
        }
        await tracker.poll()
        await tracker.poll()
        let twice = try await firstEntry(directory, clock)
        XCTAssertEqual(twice.downloads, 2)
        XCTAssertEqual(twice.bytesTransferred, 20)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertFalse(twice.isSettled)
        await tracker.stop()

        let tight = WiltedCloudSpendCaps(perThirtyDaysUSD: initialWorst + extra / 2)
        let relaunched = makeTracker(
            directory, host, PrepareFakeLauncher(root: directory, answers: answers), clock, caps: tight)
        await relaunched.poll()
        let refused = try await firstEntry(directory, clock)
        XCTAssertEqual(refused.downloads, 2, "the third download waits for admission")
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(refused.worstCaseUSD, initialWorst, accuracy: 1e-12)
        XCTAssertTrue(host.reports.contains {
            if case .waitingForLimit = $0.2 { return true }
            return false
        })
        await relaunched.updateCaps(.defaults)
        await relaunched.poll()
        let collected = try await firstEntry(directory, clock)
        XCTAssertEqual(collected.downloads, 3)
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(collected.worstCaseUSD, initialWorst + extra, accuracy: 1e-12)
        XCTAssertEqual(collected.bytesTransferred, 520)
        XCTAssertTrue(collected.isSettled && collected.saved == true)
        await relaunched.stop()
    }

    // MARK: Restart

    func testRestartedRunSwapsTheTicketRequestIDAndItsResultSaves() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-restart")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { id, _ in
            startedAnswer(id == id1 ? "wilted-prepare-old" : "wilted-prepare-new")
        }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)

        let start = prepareBase.addingTimeInterval(10)
        let end = prepareBase.addingTimeInterval(30)
        host.setWorker { request in
            let ids = request["requestIDs"] as? [String] ?? []
            if ids.contains(id1) {
                return checkResponse([id1: failedRun("run-died", executions: [
                    executionRow(name: "wilted-prepare-old", start: start, end: end, state: "failed"),
                ])])
            }
            switch request["operation"] as? String {
            case "cloud-check":
                let id = ids.first ?? ""
                return checkResponse([id: finishedRun(
                    executions: [executionRow(name: "wilted-prepare-new", start: start, end: end)],
                    usage: [], unanswered: 0)])
            case "cloud-collect":
                return collectAnswer(ok: true, bytes: 300)
            case "cloud-discard":
                return discardAnswer(ok: true, executions: [
                    executionRow(name: "wilted-prepare-new", start: start, end: end),
                ])
            default:
                throw NSError(domain: "unexpected", code: 1)
            }
        }
        await tracker.poll()
        let first = await entries(directory, clock)
        XCTAssertEqual(first.count, 2)
        let old = try XCTUnwrap(first.first { $0.requestID == id1 })
        let restarted = try XCTUnwrap(first.first { $0.requestID != id1 })
        XCTAssertEqual(old.failure, "run-died")
        XCTAssertTrue(old.isSettled)
        XCTAssertEqual(restarted.restartOf, id1)
        XCTAssertEqual(restarted.restartReason, "run-died")
        XCTAssertEqual(restarted.startState, "started")
        XCTAssertEqual(host.rebindCalls.count, 1)
        XCTAssertEqual(host.rebindCalls.first?.1, id1)
        XCTAssertEqual(host.rebindCalls.first?.2, restarted.requestID)
        XCTAssertEqual(host.ticket["ep"], restarted.requestID, "the new ID replaces the old on the ticket")
        XCTAssertEqual(launcher.launchCount, 2)

        await tracker.poll()
        let second = await entries(directory, clock)
        let saved = try XCTUnwrap(second.first { $0.requestID == restarted.requestID })
        XCTAssertTrue(saved.isSettled && saved.saved == true)
        XCTAssertEqual(saved.failure, nil)
        XCTAssertEqual(host.saveCalls.count, 1)
        XCTAssertEqual(host.saveCalls.first?.1, restarted.requestID)
        XCTAssertEqual(host.ticket["ep"], restarted.requestID)
        await tracker.stop()
    }

    func testRunThatDiesTwiceStopsWithAFailureAndStartsNoThirdRun() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-dies-twice")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { id, _ in
            startedAnswer("wilted-prepare-\(id.prefix(8))")
        }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let start = prepareBase.addingTimeInterval(10)
        let end = prepareBase.addingTimeInterval(30)
        host.setWorker { request in
            let ids = request["requestIDs"] as? [String] ?? []
            let id = ids.first ?? ""
            return checkResponse([id: failedRun("run-died", executions: [
                executionRow(name: "exec-\(id.prefix(8))", start: start, end: end, state: "failed"),
            ])])
        }
        await tracker.poll()
        let afterFirst = await entries(directory, clock)
        XCTAssertEqual(afterFirst.count, 2)
        let restarted = try XCTUnwrap(afterFirst.first { $0.restartOf == id1 })
        XCTAssertNotNil(restarted.requestID)
        await tracker.poll()
        let afterSecond = await entries(directory, clock)
        XCTAssertEqual(afterSecond.count, 2, "no third run")
        XCTAssertTrue(afterSecond.allSatisfy { $0.isSettled })
        XCTAssertTrue(afterSecond.allSatisfy { $0.failure == "run-died" })
        XCTAssertTrue(afterSecond.allSatisfy { !$0.isOpenPrepare })
        XCTAssertEqual(launcher.launchCount, 2)
        XCTAssertEqual(host.rebindCalls.count, 1)
        XCTAssertEqual(host.makeStartCalls.count, 2)
        XCTAssertTrue(host.reports.contains {
            $0.1 == restarted.requestID && $0.2 == .failed(code: "run-died")
        })
        await tracker.stop()
    }
}
