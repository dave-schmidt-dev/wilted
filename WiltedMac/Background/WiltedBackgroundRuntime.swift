import AppKit
import Darwin
import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

/// The durable identity of one helper-owned run. A running record is retained
/// across crashes until its terminal history entry has been written.
struct WiltedBackgroundRun: Codable, Sendable {
    let event: WiltedBackgroundHistory.Event
    let episodeID: String?
    let sequence: Int?
    let attempt: Int?
}

/// The helper-facing session owns active identity, stop receipts and yielding.
/// Its directory is always an explicit production or marked fixture root.
@MainActor
final class WiltedBackgroundSession {
    let directory: URL
    let history: WiltedBackgroundHistory

    private let enabled: @Sendable () -> Bool
    private let authorizationCurrent: @Sendable () -> Bool
    private let permitsAfterQuit: Bool
    private var activity: NSObjectProtocol?
    private var lastProgress: (id: UUID, text: String)?

    init(
        directory: URL,
        enabled: @escaping @Sendable () -> Bool
    ) {
        self.directory = directory
        self.history = WiltedBackgroundHistory(directory: directory)
        self.enabled = enabled
        self.authorizationCurrent = enabled
        self.permitsAfterQuit = true
    }

    private init(
        directory: URL,
        enabled: @escaping @Sendable () -> Bool,
        authorizationCurrent: @escaping @Sendable () -> Bool,
        permitsAfterQuit: Bool
    ) {
        self.directory = directory
        self.history = WiltedBackgroundHistory(directory: directory)
        self.enabled = enabled
        self.authorizationCurrent = authorizationCurrent
        self.permitsAfterQuit = permitsAfterQuit
    }

    /// Foreground-only history cannot create a run that claims it continued
    /// after quit. This factory never reads or changes service registration.
    static func foreground(directory: URL) -> WiltedBackgroundSession {
        WiltedBackgroundSession(
            directory: directory,
            enabled: { true },
            authorizationCurrent: { WiltedBackgroundService.isEnabled(preferences: .standard) },
            permitsAfterQuit: false
        )
    }

    /// The production one-shot path is the only factory that consults the
    /// current user and system authorization for after-quit work.
    static func background(directory: URL) -> WiltedBackgroundSession {
        WiltedBackgroundSession(directory: directory) {
            WiltedBackgroundService.isEnabled(preferences: .standard)
        }
    }

    /// The store can evaluate this synchronously in its final save turn,
    /// including when a worker returns before the next polling tick.
    func cancellationCheck(for id: UUID) -> @Sendable () -> Bool {
        { [directory, authorizationCurrent] in
            !authorizationCurrent() || WiltedBackgroundHandoff.stopRequested(runID: id, in: directory)
        }
    }

    func isEnabled() -> Bool { enabled() }

    /// Yielding hands the store back to an opening GUI. It is separate from an
    /// exact Stop request so a normal launch never turns into a failed job.
    var shouldYield: Bool {
        WiltedBackgroundHandoff.foregroundIsWaiting(in: directory) || !isEnabled()
    }

    func begin(
        _ event: WiltedBackgroundHistory.Event,
        episodeID: String? = nil,
        sequence: Int? = nil,
        attempt: Int? = nil
    ) throws {
        guard event.outcome == .running, event.finishedAt == nil,
              (!event.afterQuit || permitsAfterQuit), isEnabled() else {
            throw WiltedBackgroundOwnerError.readinessUnavailable
        }
        guard case .none = activeRunState() else { throw WiltedBackgroundOwnerError.ownerBusy }
        guard !WiltedBackgroundHandoff.foregroundIsWaiting(in: directory) else {
            throw WiltedBackgroundOwnerError.ownerBusy
        }

        let safeEvent = WiltedBackgroundHistory.Event(
            id: event.id, kind: event.kind, title: event.displayTitle, startedAt: event.startedAt,
            outcome: .running, afterQuit: event.afterQuit
        )
        let run = WiltedBackgroundRun(
            event: safeEvent,
            episodeID: episodeID,
            sequence: sequence,
            attempt: attempt
        )
        try write(run, to: activeRunURL)
        do {
            try publish(event: safeEvent, status: "Starting background work.", cancellable: false)
            try history.record(safeEvent)
        } catch {
            // Admission has not returned yet, so there is no work to recover.
            // An unreadable history must not leave an owner blocking every launch.
            try clearActiveRun(for: event.id)
            throw error
        }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled],
            reason: "Wilted is finishing a scheduled local task"
        )
    }

    func stopRequested(for id: UUID) -> Bool {
        if WiltedBackgroundHandoff.stopRequested(runID: id, in: directory) { return true }
        guard activeRun()?.event.id == id, activeRun()?.event.afterQuit == true else { return false }
        return !authorizationCurrent()
    }

    func exactStopRequested(for id: UUID) -> Bool {
        WiltedBackgroundHandoff.stopRequested(runID: id, in: directory)
    }

    /// Only the fixed statuses produced by the preparation and report workers
    /// may be persisted; arbitrary diagnostics never reach the status file.
    func progress(_ text: String, for id: UUID) {
        guard let run = activeRun(), run.event.id == id else { return }
        let safe = Self.safeStatus(text)
        guard lastProgress?.id != id || lastProgress?.text != safe else { return }
        let cancellable = safe != "Starting background work."
        do {
            try publish(event: run.event, status: safe, cancellable: cancellable)
            lastProgress = (id, safe)
        } catch {
            // Retry on the next update, even if the worker is in the same stage.
            lastProgress = nil
        }
    }

    func finish(_ event: WiltedBackgroundHistory.Event) throws {
        guard event.finishedAt != nil, event.outcome != .running else {
            throw WiltedBackgroundOwnerError.workerStateUncertain
        }
        // The terminal history entry is durable before the active marker is
        // removed. A newer owner's marker is never cleared by this completion.
        try history.record(event)
        guard activeRun()?.event.id == event.id else { return }
        defer { endActivity() }
        try clearActiveRun(for: event.id)
    }

    func activeRun() -> WiltedBackgroundRun? {
        guard case let .active(run) = activeRunState() else { return nil }
        return run
    }

    enum ActiveRunState {
        case none
        case active(WiltedBackgroundRun)
        case uncertain
    }

    func activeRunState() -> ActiveRunState {
        let url = activeRunURL
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0 else {
            return errno == ENOENT ? .none : .uncertain
        }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= 16_384,
              let data = try? Data(contentsOf: url),
              let run = try? JSONDecoder().decode(WiltedBackgroundRun.self, from: data),
              run.event.outcome == .running, run.event.finishedAt == nil else { return .uncertain }
        return .active(run)
    }

    func reconcileInterruptedRun(in store: LocalLibraryStore, now: Date = Date()) async throws {
        let run: WiltedBackgroundRun
        switch activeRunState() {
        case .none: return
        case let .active(value): run = value
        case .uncertain: throw WiltedBackgroundOwnerError.workerStateUncertain
        }

        let rows = try history.loadForRecovery(afterQuit: run.event.afterQuit)
        if rows.contains(where: { $0.id == run.event.id && $0.outcome != .running }) {
            try clearActiveRun(for: run.event.id)
            return
        }
        let stopped = exactStopRequested(for: run.event.id)
        let outcome: WiltedBackgroundHistory.Outcome
        if run.event.kind == .episode {
            outcome = try await WiltedMacModel.recoverBackgroundEpisode(run, stopped: stopped, in: store)
        } else {
            // A report has no safe replay marker. It is terminally interrupted
            // and will be considered by the scheduler only on a later tick.
            outcome = stopped ? .stopped : .interrupted
        }
        let reason: WiltedBackgroundHistory.Reason? = switch outcome {
        case .stopped: .stoppedByUser
        case .waiting: .waitingForRetry
        case .interrupted: run.event.afterQuit && !authorizationCurrent() ? .serviceUnavailable : .interrupted
        default: run.event.reason
        }
        let terminal = WiltedBackgroundHistory.Event(
            id: run.event.id,
            kind: run.event.kind,
            title: run.event.title,
            startedAt: run.event.startedAt,
            finishedAt: now,
            outcome: outcome,
            reason: reason,
            afterQuit: run.event.afterQuit
        )
        try finish(terminal)
    }

    func releaseActivity() { endActivity() }

    private var activeRunURL: URL {
        directory.appendingPathComponent(WiltedBackgroundOwner.activeRunName)
    }

    private func clearActiveRun(for id: UUID) throws {
        guard activeRun()?.event.id == id else { return }
        try FileManager.default.removeItem(at: activeRunURL)
        WiltedBackgroundHandoff.clearStatus(in: directory, ifMatching: id)
        WiltedBackgroundHandoff.clearStopRequest(runID: id, in: directory)
    }

    private func write(_ run: WiltedBackgroundRun, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(run)
        guard data.count <= 16_384 else { throw WiltedBackgroundOwnerError.workerStateUncertain }
        try WiltedBackgroundFile.write(data, to: url)
    }

    private func publish(
        event: WiltedBackgroundHistory.Event,
        status: String,
        cancellable: Bool
    ) throws {
        let title = event.displayTitle
        try WiltedBackgroundHandoff.publish(
            .init(
                runID: event.id,
                title: title,
                status: status,
                cancellable: cancellable,
                ownership: event.afterQuit ? "After Quit" : "While Wilted is open"
            ),
            in: directory
        )
    }

    private func endActivity() {
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
    }

    private static func kindLabel(_ kind: WiltedBackgroundHistory.Kind) -> String {
        switch kind {
        case .episode: "Preparing an episode"
        case .report: "Building the daily report"
        case .schedule: "Checking the saved schedule"
        }
    }

    private static func safeStatus(_ value: String) -> String {
        let allowed: [String: String] = [
            "Queued": "Waiting for the current job to finish.",
            "Preparing": "Preparing an episode.",
            "Downloading": "Downloading episode audio.",
            "Transcribing": "Creating a transcript.",
            "Finding ads": "Finding sponsor segments.",
            "Rendering": "Rendering prepared audio.",
            "Verifying": "Checking prepared audio.",
            "Building report": "Building the daily report.",
        ]
        return allowed[value] ?? "Working on a saved Wilted task."
    }
}

/// Runs from the executable's reserved one-shot argument. This path never
/// constructs the SwiftUI App, creates a window, registers the service or
/// accepts a production state-directory override.
@MainActor
enum WiltedBackgroundRuntime {
    nonisolated static let argument = "--wilted-background-work"

    static func waitForWorkerDrain(in directory: URL, timeout: Duration) async throws -> Bool {
        BackgroundWorkerLease.configure(directory: directory)
        let deadline = ContinuousClock.now + timeout
        while try BackgroundWorkerLease.isBusy(in: directory) {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(200))
        }
        return true
    }

    /// Shared scheduler after either production or fixture ownership has been
    /// acquired and the caller has opened the existing store. The isolated
    /// subprocess therefore exercises the same recovery, report and queue path.
    static func runOwnedWork(
        session: WiltedBackgroundSession,
        store: LocalLibraryStore,
        model: WiltedMacModel,
        now: Date = Date()
    ) async throws {
        guard !session.shouldYield else { return }
        try await session.reconcileInterruptedRun(in: store, now: now)
        guard !session.shouldYield else { return }
        model.store = store
        await model.runBackgroundReportIfDue(session: session, now: now)
        guard !session.shouldYield else { return }
        try await model.runBackgroundPreparations(session: session, now: { Date() })
    }

    static func run(arguments: [String] = ProcessInfo.processInfo.arguments) async -> Int32 {
        guard arguments.count == 2, arguments.last == argument,
              !WiltedMacModel.hostsTests else { return 64 }
        let directory: URL
        do {
            directory = try WiltedBackgroundOwner.productionDirectory()
            try WiltedBackgroundOwner.prepareDirectory(directory)
        } catch {
            return 0
        }

        let owner = WiltedBackgroundOwner(directory: directory)
        guard (try? owner.tryBackgroundOwnership()) == true else {
            return 0
        }
        defer { owner.release() }

        // A foreground open has priority. It publishes its request before it
        // waits for this lock, so no subsequent queue item is admitted.
        guard WiltedBackgroundService.isEnabled(preferences: .standard) else {
            WiltedBackgroundWarning.write(.serviceNotEnabled, in: directory)
            return 0
        }
        let libraryURL = directory.appendingPathComponent("library.sqlite")
        guard WiltedBackgroundReadiness.isCurrent(in: directory, libraryURL: libraryURL) else {
            WiltedBackgroundWarning.write(.readinessMissing, in: directory)
            return 0
        }

        // An old owner may have left a worker child running. Do not open
        // SQLite or recover its ticket until the exact lease drains.
        do {
            guard try await waitForWorkerDrain(in: directory, timeout: .seconds(2)) else {
                WiltedBackgroundWarning.write(.workerStillRunning, in: directory)
                return 0
            }
        } catch {
            WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
            return 0
        }

        let session = WiltedBackgroundSession.background(directory: directory)
        defer { session.releaseActivity() }

        if case .uncertain = session.activeRunState() {
            WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
            return 0
        }
        guard !WiltedBackgroundHandoff.foregroundIsWaiting(in: directory) else { return 0 }

        do {
            let store = try LocalLibraryStore(url: libraryURL, migrate: false)
            let model = WiltedMacModel(
                arguments: [],
                stateDirectoryOverride: directory,
                preferences: .standard,
                backgroundExecution: true
            )
            WiltedBackgroundWarning.clear(in: directory)
            try await runOwnedWork(session: session, store: store, model: model)
            return 0
        } catch WiltedBackgroundOwnerError.workerStateUncertain {
            WiltedBackgroundWarning.write(.interruptedRun, in: directory)
            return 0
        } catch {
            WiltedBackgroundWarning.write(.stateUnavailable, in: directory)
            return 0
        }
    }
}
