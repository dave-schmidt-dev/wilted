import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedCloudPrepareTrackerRuleTests: XCTestCase {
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

    // MARK: Start rules

    func testUncertainStartWaitsAndFailsStartUnknownAfter24Hours() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-uncertain-schedule")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { _, _ in unknownStartAnswer() }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        host.setWorker { _ in throw NSError(domain: "unknown", code: 1) }
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        XCTAssertEqual(launcher.launchCount, 1)
        clock.advance(29)
        await tracker.poll()
        XCTAssertEqual(launcher.launchCount, 1, "waits 30 s")
        clock.advance(1)
        await tracker.poll()
        XCTAssertEqual(launcher.launchCount, 2)
        XCTAssertEqual(launcher.launches.last?.request["uncertain"] as? Bool, true)
        clock.advance(59)
        await tracker.poll()
        XCTAssertEqual(launcher.launchCount, 2, "waits 1 minute")
        clock.advance(1)
        await tracker.poll()
        XCTAssertEqual(launcher.launchCount, 3)
        clock.advance(24 * 60 * 60)
        await tracker.poll()
        let entry = try await firstEntry(directory, clock)
        XCTAssertEqual(entry.failure, "start-unknown")
        XCTAssertTrue(entry.isSettled)
        XCTAssertTrue(host.reports.contains {
            if case .failed(let code) = $0.2 { return code == "start-unknown" }
            return false
        })
        let launches = launcher.launchCount
        await tracker.poll()
        XCTAssertEqual(launcher.launchCount, launches, "nothing more is started")
        await tracker.stop()
    }

    func testStartHandoversAndLimitWaitingFollowTheRefusalKind() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-handover")
        let clock = PrepareTestClock()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in failedStartAnswer("cloud-too-long") })
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        XCTAssertEqual(host.handOvers.last?.2, .thisMac)
        let noneAfterTooLong = await entries(directory, clock)
        XCTAssertTrue(noneAfterTooLong.isEmpty, "no reservation remains")
        XCTAssertFalse(host.reports.contains {
            if case .failed = $0.2 { return true }
            return false
        })
        await tracker.stop()

        let tight = WiltedCloudSpendCaps(perThirtyDaysUSD: 0.01)
        let tightHost = PrepareTestHost()
        let tightLauncher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec") })
        let tightTracker = makeTracker(directory, tightHost, tightLauncher, clock, caps: tight)
        await tightTracker.start(episodeID: "ep2", requestID: id2, statedSeconds: 600)
        XCTAssertEqual(tightHost.handOvers.last?.2, .limitTakeover)
        let emptyEntries = await entries(directory, clock)
        XCTAssertTrue(emptyEntries.isEmpty)
        await tightTracker.stop()

        let worst = WiltedCloudPreparePricing.worstCaseUSD(statedAudioSeconds: 600, modelRequests: 1)
        let busyCaps = WiltedCloudSpendCaps(perThirtyDaysUSD: worst + 0.02)
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let other = try await ledger.reserve(
            episodeID: "other", duration: 7_200, caps: .defaults, now: clock.now)
        let busyHost = PrepareTestHost()
        let busyLauncher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-busy") })
        let busyTracker = makeTracker(directory, busyHost, busyLauncher, clock, caps: busyCaps)
        await busyTracker.start(episodeID: "ep3", requestID: id3, statedSeconds: 600)
        XCTAssertTrue(busyHost.reports.contains { $0.2 == .waitingForLimit })
        let busyEntries = await entries(directory, clock)
        XCTAssertTrue(busyEntries.isEmpty)
        try await ledger.settle(id: other.id, seconds: 0, executionName: "zero", now: clock.now)
        await busyTracker.retryWaitingStarts()
        let started = try await firstEntry(directory, clock)
        XCTAssertEqual(started.requestID, id3)
        XCTAssertEqual(started.startState, "started")
        XCTAssertEqual(busyLauncher.launchCount, 1)
        await busyTracker.stop()
    }

    func testFetchFailureHandsOverToTheUploadPath() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-upload-handover")
        let clock = PrepareTestClock()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-a") })
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let start = prepareBase.addingTimeInterval(10)
        let end = prepareBase.addingTimeInterval(30)
        host.setWorker { _ in
            checkResponse([id1: failedRun("dns_failed", executions: [
                executionRow(name: "exec-a", start: start, end: end, state: "failed"),
            ])])
        }
        await tracker.poll()
        let entry = try await firstEntry(directory, clock)
        XCTAssertEqual(entry.failure, "dns_failed")
        XCTAssertTrue(entry.isSettled)
        XCTAssertEqual(host.handOvers.last?.2, .uploadPath)
        XCTAssertFalse(host.reports.contains {
            if case .failed = $0.2 { return true }
            return false
        })
        await tracker.stop()
    }

    // MARK: Money and duplicates

    private func running(_ id: String) -> Data {
        checkResponse([id: finishedRun(executions: [executionRow(
            name: "exec-a", start: prepareBase.addingTimeInterval(10), end: prepareBase.addingTimeInterval(30))])])
    }

    func testTwoStartsAtOnceMakeOneReservationAndOneLaunchWithTheReservedLength() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-double-start")
        let clock = PrepareTestClock()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-a") })
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        async let first: Void = tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        async let second: Void = tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        _ = await (first, second)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let all = await entries(directory, clock)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(launcher.launchCount, 1)
        XCTAssertEqual(host.makeStartCalls.map(\.2), [1_050], "the request carries the reserved length")
        await tracker.stop()
    }

    func testARepeatedStartRefusedBeforeTheWorkerLooksKeepsTheReservation() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-repeat-refused")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { _, uncertain in
            uncertain ? failedStartAnswer("invalid-request") : unknownStartAnswer()
        }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        clock.advance(30)
        await tracker.poll()
        XCTAssertEqual(launcher.launchCount, 2)
        XCTAssertEqual(Set(launcher.launches.map(\.requestID)), [id1], "same request ID every time")
        let entry = try await firstEntry(directory, clock)
        XCTAssertEqual(entry.startState, "uncertain")
        XCTAssertFalse(entry.isSettled)
        await tracker.stop()
    }

    func testAnUncertainStartStaysUnknownWhileTheListCannotBeRead() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-uncertain-unreadable")
        let clock = PrepareTestClock()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in unknownStartAnswer() })
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        await tracker.poll()
        clock.advance(24 * 60 * 60)
        await tracker.poll()
        let entry = try await firstEntry(directory, clock)
        XCTAssertEqual(entry.failure, "start-unknown")
        XCTAssertEqual(try XCTUnwrap(entry.settledUSD), entry.worstCaseUSD, accuracy: 1e-12)
        XCTAssertEqual(launcher.launchCount, 1, "expiry starts nothing")
        await tracker.stop()
    }

    // MARK: Restart and save safety

    private func diedRun(_ id: String) -> Data {
        checkResponse([id: failedRun("run-died", executions: [executionRow(
            name: "exec-a", start: prepareBase.addingTimeInterval(10),
            end: prepareBase.addingTimeInterval(30), state: "failed")])])
    }

    func testARestartInterruptedAfterTheTicketChangedResumesAtRelaunch() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-restart-resume")
        let clock = PrepareTestClock()
        let answers = PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-a") }
        let launcher = PrepareFakeLauncher(root: directory, answers: answers)
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        host.setRebindThrows(true)
        let died = diedRun(id1)
        host.setWorker { _ in died }
        await tracker.poll()
        let intent = try await firstEntry(directory, clock)
        let newID = try XCTUnwrap(intent.restartPending)
        XCTAssertTrue(intent.isOpenPrepare)
        XCTAssertEqual(launcher.launchCount, 1)
        await tracker.stop()

        host.setRebindThrows(false)
        host.setHeldTicket(newID)
        let relaunched = makeTracker(directory, host, launcher, clock)
        await relaunched.poll()
        let all = await entries(directory, clock)
        XCTAssertEqual(all.map(\.requestID), [id1, newID])
        XCTAssertNil(all[0].restartPending)
        XCTAssertTrue(all[0].isSettled)
        XCTAssertEqual(launcher.launchCount, 2)
        await relaunched.stop()
    }

    func testATicketThatNoLongerHoldsTheOldIDGetsNoNewRun() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-restart-refused")
        let clock = PrepareTestClock()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-a") })
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        host.setRebindResult(false)
        let died = diedRun(id1)
        host.setWorker { request in
            request["operation"] as? String == "cloud-discard" ? discardAnswer(ok: true) : died
        }
        await tracker.poll()
        await tracker.poll()
        let all = await entries(directory, clock)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.discard, true)
        XCTAssertEqual(all.first?.isOpenPrepare, false)
        XCTAssertEqual(launcher.launchCount, 1)
        await tracker.stop()
    }

    func testASavedRunWhoseDiscardFailedIsNeverRestarted() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-saved-gone")
        let clock = PrepareTestClock()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-a") })
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let finished = running(id1)
        host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check": return finished
            case "cloud-collect": return collectAnswer(ok: true, bytes: 100)
            default: return discardAnswer(ok: false)
            }
        }
        await tracker.poll()
        let gone = checkResponse([id1: [
            "state": "gone", "discarded": false, "executions": [[String: Any]](),
        ]])
        host.setWorker { request in
            request["operation"] as? String == "cloud-check" ? gone : discardAnswer(ok: true)
        }
        await tracker.poll()
        let all = await entries(directory, clock)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all.first?.isOpenPrepare, false)
        XCTAssertNil(all.first?.failure)
        XCTAssertEqual(launcher.launchCount, 1)
        XCTAssertEqual(host.saveCalls.count, 1)
        await tracker.stop()
    }

    func testDiscardRacingAStartSettlesOnlyAfterTheRunIsKnown() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-discard-start")
        let clock = PrepareTestClock()
        let host = PrepareTestHost()
        let gate = PrepareTestGate()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-a") })
        launcher.holdResults()
        let tracker = WiltedCloudPrepareTracker(
            directory: directory, host: host.host(), launcher: launcher, now: { clock.now },
            sleep: { _ in await gate.wait() }, resultTimeout: 100)
        host.setWorker { _ in discardAnswer(ok: true) }
        let starting = Task { await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600) }
        await gate.entered()
        await tracker.discard(requestID: id1)
        let during = try await firstEntry(directory, clock)
        XCTAssertEqual(during.discard, true)
        XCTAssertFalse(during.isSettled, "the run may still be submitted")
        launcher.releaseResults()
        await gate.open()
        await starting.value
        let after = try await firstEntry(directory, clock)
        XCTAssertTrue(after.isSettled)
        XCTAssertFalse(after.isOpenPrepare)
        await tracker.stop()
    }

    func testACollectAnswerOverTwoMegabytesIsSavedAfterOneDownload() async throws {
        let id1 = self.id1
        let directory = wiltedTemporaryDirectory("prepare-large-answer")
        let clock = PrepareTestClock()
        let launcher = PrepareFakeLauncher(
            root: directory, answers: PrepareTestLaunchAnswers { _, _ in startedAnswer("exec-a") })
        let host = PrepareTestHost()
        let tracker = makeTracker(directory, host, launcher, clock)
        await tracker.start(episodeID: "ep", requestID: id1, statedSeconds: 600)
        let finished = running(id1)
        let large = prepareJSON([
            "ok": true, "operation": "cloud-collect", "protocolVersion": 2, "bytesTransferred": 300,
            "result": ["transcript": String(repeating: "x", count: 3 * 1_024 * 1_024)],
        ])
        host.setWorker { request in
            switch request["operation"] as? String {
            case "cloud-check": return finished
            case "cloud-collect": return large
            default: return discardAnswer(ok: true)
            }
        }
        await tracker.poll()
        await tracker.poll()
        let entry = try await firstEntry(directory, clock)
        XCTAssertEqual(entry.downloads, 1)
        XCTAssertEqual(entry.saved, true)
        XCTAssertEqual(host.saveCalls.map(\.2), [large])
        await tracker.stop()
    }
}
