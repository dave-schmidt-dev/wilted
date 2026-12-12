import Foundation
import WiltedLibrary
import XCTest
@testable import WiltediOS

@MainActor
final class LibraryBackgroundRefreshTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ current: Date) { self.current = current }
        var now: Date { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current.addTimeInterval(seconds) } }
    }

    private final class Scheduler: LibraryBackgroundRefreshScheduling {
        var acceptsRegistration = true
        var refusesSubmission = false
        private(set) var registrations = 0
        private(set) var submissions: [Date] = []
        private var pendingDate: Date?
        private var pendingWithoutBeginDate = false
        private var pauseNextPendingQuery = false
        private var pendingQueryContinuation: CheckedContinuation<Bool, Never>?
        private var launchHandler: (@MainActor (any LibraryBackgroundRefreshTask) -> Void)?
        private(set) var pendingQueryStarted = false

        func register(launchHandler: @escaping @MainActor (any LibraryBackgroundRefreshTask) -> Void) -> Bool {
            registrations += 1
            guard acceptsRegistration else { return false }
            self.launchHandler = launchHandler
            return true
        }

        func hasPendingRequest(earlierThan date: Date) async -> Bool {
            if pauseNextPendingQuery {
                pauseNextPendingQuery = false
                pendingQueryStarted = true
                return await withCheckedContinuation { pendingQueryContinuation = $0 }
            }
            if pendingWithoutBeginDate { return true }
            return pendingDate.map { $0 <= date } ?? false
        }

        func submit(earliestBeginDate: Date) throws {
            if refusesSubmission { throw SubmissionRefused() }
            submissions.append(earliestBeginDate)
            pendingDate = earliestBeginDate
            pendingWithoutBeginDate = false
        }

        func launch(_ task: FakeTask) {
            pendingDate = nil
            pendingWithoutBeginDate = false
            launchHandler?(task)
        }

        func keepRequestWithoutBeginDate() {
            pendingDate = nil
            pendingWithoutBeginDate = true
        }

        func pauseNextPendingQueryForTest() {
            pauseNextPendingQuery = true
            pendingQueryStarted = false
        }

        func finishPendingQueryForTest(returning result: Bool) {
            pendingQueryContinuation?.resume(returning: result)
            pendingQueryContinuation = nil
        }
    }

    private struct SubmissionRefused: Error {}

    private final class FakeTask: LibraryBackgroundRefreshTask {
        var expireWhenHandlerIsSet = false
        var expirationHandler: (@MainActor () -> Void)? {
            didSet {
                guard expireWhenHandlerIsSet, let expirationHandler else { return }
                expireWhenHandlerIsSet = false
                expirationHandler()
            }
        }
        private(set) var completions: [Bool] = []

        func setTaskCompleted(success: Bool) { completions.append(success) }
        func expire() { expirationHandler?() }
    }

    private actor Barrier {
        private var entered = false
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []
        private var release: CheckedContinuation<Void, Never>?

        func block() async {
            entered = true
            entryWaiters.forEach { $0.resume() }
            entryWaiters.removeAll()
            await withCheckedContinuation { release = $0 }
        }

        func waitUntilEntered() async {
            guard !entered else { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }

        func open() {
            release?.resume()
            release = nil
        }
    }

    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeRefresh(
        scheduler: Scheduler,
        clock: Clock,
        wake: @escaping @MainActor (LibraryBackgroundRefreshRun) async -> Bool = { _ in true },
        cancel: @escaping @MainActor (LibraryBackgroundRefreshRun) -> Void = { _ in }
    ) -> LibraryBackgroundRefresh {
        LibraryBackgroundRefresh(scheduler: scheduler, now: { clock.now }, wake: wake, cancelOwnedRound: cancel)
    }

    func testLaunchRegistrationUsesBundleDeclarationsAndRunsOnceThroughTheFakeScheduler() async {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        let identifiers = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        XCTAssertTrue(modes?.contains("fetch") == true, "the hosted app declares fetch mode")
        XCTAssertTrue(identifiers?.contains(LibraryBackgroundRefresh.identifier) == true,
                      "the hosted app permits the same refresh identifier registered at launch")

        let scheduler = Scheduler(), clock = Clock(start)
        let refresh = makeRefresh(scheduler: scheduler, clock: clock)
        XCTAssertTrue(refresh.registerLaunchHandler(bundle: .main))
        XCTAssertTrue(refresh.registerLaunchHandler(bundle: .main))
        XCTAssertEqual(scheduler.registrations, 1, "the production registration path registers the identifier exactly once")
        await refresh.scheduleNextHour()
        XCTAssertEqual(scheduler.submissions, [start.addingTimeInterval(SyncCadence.phoneIdleInterval)])
    }

    func testAnEarlierPendingRequestIsKeptAcrossCoordinatorInstances() async {
        let scheduler = Scheduler(), clock = Clock(start)
        let first = makeRefresh(scheduler: scheduler, clock: clock)
        XCTAssertTrue(first.registerLaunchHandler(bundle: .main))
        await first.scheduleNextHour()
        let scheduled = scheduler.submissions[0]

        clock.advance(by: 600)
        let relaunched = makeRefresh(scheduler: scheduler, clock: clock)
        XCTAssertTrue(relaunched.registerLaunchHandler(bundle: .main))
        await relaunched.scheduleNextHour()
        XCTAssertEqual(scheduler.submissions, [scheduled], "a request already pending before the new hour is not postponed")

        scheduler.keepRequestWithoutBeginDate()
        await relaunched.scheduleNextHour()
        XCTAssertEqual(scheduler.submissions.count, 1, "an existing request without an earliest date is preserved")
    }

    func testRegistrationAndSubmissionRefusalAllowLaterRetries() async {
        let scheduler = Scheduler(), clock = Clock(start)
        let refresh = makeRefresh(scheduler: scheduler, clock: clock)
        scheduler.acceptsRegistration = false
        XCTAssertFalse(refresh.registerLaunchHandler(bundle: .main))
        await refresh.scheduleNextHour()
        XCTAssertTrue(scheduler.submissions.isEmpty, "a task is not submitted without a registered handler")

        scheduler.acceptsRegistration = true
        XCTAssertTrue(refresh.registerLaunchHandler(bundle: .main))
        scheduler.refusesSubmission = true
        await refresh.scheduleNextHour()
        XCTAssertTrue(scheduler.submissions.isEmpty)
        scheduler.refusesSubmission = false
        await refresh.scheduleNextHour()
        XCTAssertEqual(scheduler.submissions, [start.addingTimeInterval(SyncCadence.phoneIdleInterval)])
    }

    func testDeliveryRearmsSynchronouslyAndWinsAgainstAConsumedPendingQuery() async {
        let scheduler = Scheduler(), clock = Clock(start)
        var wakeCount = 0
        let refresh = makeRefresh(scheduler: scheduler, clock: clock, wake: { _ in wakeCount += 1; return true })
        XCTAssertTrue(refresh.registerLaunchHandler(bundle: .main))
        scheduler.pauseNextPendingQueryForTest()
        let ordinarySchedule = Task { await refresh.scheduleNextHour() }
        await waitUntil { scheduler.pendingQueryStarted }

        let task = FakeTask()
        scheduler.launch(task)
        XCTAssertEqual(scheduler.submissions, [start.addingTimeInterval(SyncCadence.phoneIdleInterval)],
                       "delivery submits the successor before starting its wake")
        scheduler.finishPendingQueryForTest(returning: true)
        await ordinarySchedule.value
        await waitUntil { task.completions.count == 1 }
        XCTAssertEqual(scheduler.submissions.count, 1,
                       "the stale query for the consumed request cannot cause a duplicate or undo re-arming")
        XCTAssertEqual(wakeCount, 1)
        XCTAssertEqual(task.completions, [true])
    }

    func testDeliveryRearmsBeforeImmediateExpirationAndDoesNotStartWake() async {
        let scheduler = Scheduler(), clock = Clock(start)
        var wakeCount = 0
        var cancelled: [UUID] = []
        let refresh = makeRefresh(scheduler: scheduler, clock: clock, wake: { _ in
            wakeCount += 1
            return true
        }, cancel: { cancelled.append($0.id) })
        XCTAssertTrue(refresh.registerLaunchHandler(bundle: .main))
        await refresh.scheduleNextHour()

        let task = FakeTask()
        task.expireWhenHandlerIsSet = true
        scheduler.launch(task)

        XCTAssertEqual(scheduler.submissions.count, 2, "the successor is submitted synchronously before expiration")
        XCTAssertEqual(task.completions, [false])
        XCTAssertEqual(cancelled.count, 1)
        XCTAssertEqual(wakeCount, 0, "an already-expired run does not start work")
    }

    func testExpiryCancelsOwnedWorkRearmsAndIgnoresALateSuccess() async {
        let scheduler = Scheduler(), clock = Clock(start), barrier = Barrier()
        var cancelled: [UUID] = []
        var wakeReturned = false
        let refresh = makeRefresh(scheduler: scheduler, clock: clock, wake: { _ in
            await barrier.block()
            wakeReturned = true
            return true
        }, cancel: { cancelled.append($0.id) })
        XCTAssertTrue(refresh.registerLaunchHandler(bundle: .main))
        await refresh.scheduleNextHour()

        let task = FakeTask()
        scheduler.launch(task)
        await barrier.waitUntilEntered()
        await waitForSubmissionCount(2, scheduler: scheduler)
        task.expire()
        XCTAssertEqual(task.completions, [false])
        XCTAssertEqual(cancelled.count, 1, "expiration cancels the round owned by this task")

        await barrier.open()
        await waitUntil { wakeReturned }
        XCTAssertEqual(task.completions, [false], "late success cannot complete an expired task twice")
    }

    func testOverlappingLaunchEndsOnlyTheAdditionalTask() async {
        let scheduler = Scheduler(), clock = Clock(start), barrier = Barrier()
        let refresh = makeRefresh(scheduler: scheduler, clock: clock, wake: { _ in
            await barrier.block()
            return true
        })
        XCTAssertTrue(refresh.registerLaunchHandler(bundle: .main))
        await refresh.scheduleNextHour()
        let first = FakeTask()
        scheduler.launch(first)
        await barrier.waitUntilEntered()
        await waitForSubmissionCount(2, scheduler: scheduler)

        let overlapping = FakeTask()
        scheduler.launch(overlapping)
        XCTAssertEqual(overlapping.completions, [false])
        XCTAssertTrue(first.completions.isEmpty, "a rejected overlapping launch leaves the active owner alone")

        await barrier.open()
        await waitUntil { first.completions.count == 1 }
        XCTAssertEqual(first.completions, [true])
        XCTAssertEqual(overlapping.completions, [false])
    }

    private func waitForSubmissionCount(_ count: Int, scheduler: Scheduler) async {
        for _ in 0..<500 where scheduler.submissions.count < count { await Task.yield() }
        XCTAssertGreaterThanOrEqual(scheduler.submissions.count, count)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() { await Task.yield() }
        XCTAssertTrue(condition())
    }
}
