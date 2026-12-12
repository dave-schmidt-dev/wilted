import BackgroundTasks
import Foundation
import OSLog
import WiltedLibrary

private let backgroundRefreshLog = Logger(subsystem: "com.zerodelta.wilted", category: "LibraryBackgroundRefresh")

/// The system's background refresh task, reduced to what the hourly refresh needs; a fake stands in
/// for it in tests, because the real one exists only where the app declares the task.
@MainActor
protocol LibraryBackgroundRefreshTask: AnyObject {
    /// Called when the system ends the task early (time, resources); the owner stops its work.
    var expirationHandler: (@MainActor () -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

/// The scheduling seam the hourly refresh talks to. The live one wraps `BGTaskScheduler`; tests
/// inject a fake, so no test ever touches the real scheduler.
@MainActor
protocol LibraryBackgroundRefreshScheduling: AnyObject {
    /// Installs the one launch handler for the refresh task; false when the system refuses it
    /// (`.notPermitted`, or background refresh unavailable).
    func register(launchHandler: @escaping @MainActor (any LibraryBackgroundRefreshTask) -> Void) -> Bool
    /// True when this identifier already has work that begins no later than `date`.
    func hasPendingRequest(earlierThan date: Date) async -> Bool
    /// Submits the request; throws when the system refuses it.
    func submit(earliestBeginDate: Date) throws
}

/// One wake's run: the single owner of its task's completion and of the round it may cancel.
@MainActor
final class LibraryBackgroundRefreshRun {
    let id = UUID()
    private(set) var task: (any LibraryBackgroundRefreshTask)?
    private(set) var work: Task<Void, Never>?
    private(set) var isExpired = false
    private var completed = false

    var isFinished: Bool { completed }

    func attach(task: any LibraryBackgroundRefreshTask) { self.task = task }
    func start(work: Task<Void, Never>) { self.work = work }

    /// Completes the task exactly once; a late finish after an expiration cannot complete it twice.
    func complete(success: Bool) {
        guard !completed else { return }
        completed = true
        task?.setTaskCompleted(success: success)
    }

    /// The system ended the task early: this run's owned work is cancelled and the task completes
    /// at once, so a blocked fetch cannot hold the expiration open.
    func expire() {
        guard !completed else { return }
        isExpired = true
        work?.cancel()
        complete(success: false)
    }
}

/// Requests and runs the phone's hourly library refresh (`BGAppRefreshTaskRequest`, fetch mode).
/// The system chooses the actual moment: the hour is a budget, never a delivery guarantee.
@MainActor
final class LibraryBackgroundRefresh {
    static let identifier = "com.zerodelta.wilted.ios.library-refresh"

    /// Retries a refused request on a later real foreground activation without touching the live
    /// scheduler in an XCTest host or UI fixture.
    static func retryScheduleOnLiveActivation() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        #if DEBUG
        guard LibraryUITestFixture.scenario() == nil else { return }
        #endif
        Task { await shared.scheduleNextHour() }
    }

    /// The production coordinator, wired to the shared runtime. Only a real launch reads it; tests
    /// build their own with a fake scheduler and fake time.
    static let shared = LibraryBackgroundRefresh(
        scheduler: LiveBackgroundRefreshScheduler.shared,
        wake: { run in await LibraryRuntime.shared.performBackgroundRefresh(run: run) },
        cancelOwnedRound: { run in LibraryRuntime.shared.cancelOwnedRefresh(run: run) })

    private let scheduler: any LibraryBackgroundRefreshScheduling
    private let now: @Sendable () -> Date
    private let wake: @MainActor (LibraryBackgroundRefreshRun) async -> Bool
    private let cancelOwnedRound: @MainActor (LibraryBackgroundRefreshRun) -> Void
    private var launchHandlerRegistered = false
    private var scheduling = false
    private var schedulingGeneration = 0
    private var activeRun: LibraryBackgroundRefreshRun?

    init(
        scheduler: any LibraryBackgroundRefreshScheduling,
        now: @escaping @Sendable () -> Date = { Date() },
        wake: @escaping @MainActor (LibraryBackgroundRefreshRun) async -> Bool,
        cancelOwnedRound: @escaping @MainActor (LibraryBackgroundRefreshRun) -> Void
    ) {
        self.scheduler = scheduler
        self.now = now
        self.wake = wake
        self.cancelOwnedRound = cancelOwnedRound
    }

    /// Registers the one launch handler, which `BGTaskScheduler` requires before
    /// `application(_:didFinishLaunchingWithOptions:)` returns. The app must declare the fetch
    /// background mode and the task identifier; a missing declaration or system refusal is logged
    /// without account or personal data. Registering the same identifier twice would kill the app,
    /// so this is once only.
    @discardableResult
    func registerLaunchHandler(bundle: Bundle = .main) -> Bool {
        guard (bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?.contains("fetch") == true else {
            backgroundRefreshLog.notice("The hourly refresh is not registered: the fetch background mode is not declared.")
            return false
        }
        guard (bundle.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])?
            .contains(Self.identifier) == true else {
            backgroundRefreshLog.notice("The hourly refresh is not registered: its task identifier is not permitted.")
            return false
        }
        guard !launchHandlerRegistered else { return true }
        launchHandlerRegistered = scheduler.register { [weak self] task in self?.launched(task) }
        if !launchHandlerRegistered {
            backgroundRefreshLog.notice("The system refused the hourly refresh launch handler (reason=registration_refused).")
        }
        return launchHandlerRegistered
    }

    /// Requests the next hourly refresh: `earliestBeginDate` is one hour away. Submitting replaces
    /// a pending request with the same identifier, so a pending request that starts earlier is
    /// kept; only an absent or later request is replaced. System delivery is best effort.
    func scheduleNextHour() async {
        guard launchHandlerRegistered, !scheduling else { return }
        scheduling = true
        defer { scheduling = false }
        let earliest = now().addingTimeInterval(SyncCadence.phoneIdleInterval)
        let generation = schedulingGeneration
        let hasEarlierRequest = await scheduler.hasPendingRequest(earlierThan: earliest)
        // A delivered task submits its successor synchronously. Its request must win over this
        // older query, which may still report the request the system just consumed.
        guard generation == schedulingGeneration, !hasEarlierRequest else { return }
        submitNextHour()
    }

    /// Shares the same non-suspending refusal handling between normal scheduling and delivery.
    private func submitNextHour() {
        let earliest = now().addingTimeInterval(SyncCadence.phoneIdleInterval)
        do {
            try scheduler.submit(earliestBeginDate: earliest)
        } catch {
            let nsError = error as NSError
            let reason = nsError.domain == "BGTaskSchedulerErrorDomain"
                ? "scheduler_code_\(nsError.code)" : "system_refused"
            backgroundRefreshLog.notice("The hourly refresh request was refused (reason=\(reason, privacy: .public)).")
        }
    }

    /// The system launched the refresh task. The run owns exactly one completion, and the next hour
    /// is requested right away, so an error or an expiration cannot leave a gap.
    private func launched(_ task: any LibraryBackgroundRefreshTask) {
        schedulingGeneration += 1
        submitNextHour()
        guard activeRun == nil else {
            // The system does not launch two refresh tasks of one identifier; if it ever did, the
            // running run keeps the single ownership and the extra task ends at once.
            backgroundRefreshLog.notice("An overlapping hourly refresh task ended without running.")
            task.setTaskCompleted(success: false)
            return
        }
        let run = LibraryBackgroundRefreshRun()
        run.attach(task: task)
        activeRun = run
        task.expirationHandler = { [weak self, weak run] in
            guard let self, let run else { return }
            self.expired(run)
        }
        guard !run.isExpired else { return }
        run.start(work: Task { [weak self, weak run] in
            guard let self, let run else { return }
            let success = await self.wake(run)
            self.finished(run, success: success)
        })
    }

    private func expired(_ run: LibraryBackgroundRefreshRun) {
        guard activeRun === run, !run.isFinished else { return }
        activeRun = nil
        run.expire()
        cancelOwnedRound(run)
    }

    private func finished(_ run: LibraryBackgroundRefreshRun, success: Bool) {
        guard activeRun === run, !run.isFinished else { return }
        activeRun = nil
        run.complete(success: success)
    }
}

// MARK: - The model's side of the wake

extension LibraryAppModel {
    /// The quiet full read a background wake runs: the library state and every offer, with no
    /// spinner, coalesced with whatever round is already running. `run` is the wake's own run:
    /// only its expiration may cancel a round it started, and a round it joins (a foreground fetch)
    /// is never the wake's to cancel. Returns true only when a fresh full state read was fetched,
    /// applied and saved in this invocation or the shared round it joined — never from a queued
    /// count or an older timestamp.
    @discardableResult
    func backgroundStateRefresh(owner run: LibraryBackgroundRefreshRun? = nil) async -> Bool {
        guard run?.isExpired != true else { return false }
        if let throttle = await throttleGate.state, now() < throttle.retryAt { return false }
        let saved = await store.state()
        guard !accountQuarantined, !saved.reviewHold else { return false }
        await tickState.tick?.noteExternalRound()
        guard run?.isExpired != true else { return false }
        let succeeded = await refreshAndReportResult(.quietFull, ownedBy: run)
        return succeeded && run?.isExpired != true
    }
}

// MARK: - Live scheduler

/// The live `BGAppRefreshTask` scheduling. One instance per process: registering the same
/// identifier twice kills the app, so `registered` is checked first.
@MainActor
final class LiveBackgroundRefreshScheduler: LibraryBackgroundRefreshScheduling {
    static let shared = LiveBackgroundRefreshScheduler()

    private var registered = false

    private init() {}

    func register(launchHandler: @escaping @MainActor (any LibraryBackgroundRefreshTask) -> Void) -> Bool {
        guard !registered else { return true }
        registered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: LibraryBackgroundRefresh.identifier, using: nil,
            launchHandler: mainActorCallback { (task: BGTask) in
                guard let refresh = task as? BGAppRefreshTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                launchHandler(SystemRefreshTask(refresh))
            })
        return registered
    }

    func hasPendingRequest(earlierThan date: Date) async -> Bool {
        let identifier = LibraryBackgroundRefresh.identifier
        return await withCheckedContinuation { continuation in
            BGTaskScheduler.shared.getPendingTaskRequests { requests in
                let request = requests.first { $0.identifier == identifier }
                let beginsEarlier = request.map { $0.earliestBeginDate.map { $0 <= date } ?? true } ?? false
                continuation.resume(returning: beginsEarlier)
            }
        }
    }

    func submit(earliestBeginDate: Date) throws {
        let request = BGAppRefreshTaskRequest(identifier: LibraryBackgroundRefresh.identifier)
        request.earliestBeginDate = earliestBeginDate
        try BGTaskScheduler.shared.submit(request)
    }
}

/// The system's refresh task, adapted; its expiration handler hops to the main actor through the
/// existing `mainActorCallback` bridge.
@MainActor
private final class SystemRefreshTask: LibraryBackgroundRefreshTask {
    private let task: BGAppRefreshTask
    var expirationHandler: (@MainActor () -> Void)? {
        didSet { task.expirationHandler = mainActorCallback { [weak self] in self?.expirationHandler?() } }
    }

    init(_ task: BGAppRefreshTask) { self.task = task }

    func setTaskCompleted(success: Bool) { task.setTaskCompleted(success: success) }
}
