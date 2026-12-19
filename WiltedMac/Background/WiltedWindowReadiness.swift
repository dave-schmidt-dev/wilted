import CryptoKit
import Foundation
import Observation
import WiltedProducer

/// The readiness engine for one Off-peak opening: a list of named checks, each
/// answering ready, warning or failed with a plain reason and fix. Checks run
/// together. Each has its own time limit and the whole run has a hard cap, so
/// a hung check fails alone and never blocks the others (W-INV-001).
struct WiltedWindowReadiness: Sendable {
    typealias Mode = WiltedWindowRecord.TranscriptionMode

    static let checkTimeout: Duration = .seconds(20)
    static let totalTimeout: Duration = .seconds(90)

    enum Status: String, Codable, Equatable, Sendable {
        case ready, warning, failed

        var rank: Int {
            switch self {
            case .ready: 0
            case .warning: 1
            case .failed: 2
            }
        }
    }

    /// What a check reports. A reason and fix are required for a warning or failure.
    struct Outcome: Equatable, Sendable {
        let status: Status
        let reason: String?
        let fix: String?

        static func ready(_ note: String? = nil) -> Outcome { Outcome(status: .ready, reason: note, fix: nil) }
        static func warning(_ reason: String, fix: String) -> Outcome {
            Outcome(status: .warning, reason: reason, fix: fix)
        }
        static func failed(_ reason: String, fix: String) -> Outcome {
            Outcome(status: .failed, reason: reason, fix: fix)
        }
    }

    struct Check: Sendable {
        let id: String
        let title: String
        let run: @Sendable () async -> Outcome
    }

    struct CheckResult: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let status: Status
        let reason: String?
        let fix: String?
    }

    /// What a result is valid for: one opening, one mode, one configuration.
    struct Binding: Codable, Equatable, Sendable {
        let opening: Date
        let mode: Mode
        let configDigest: String

        func matches(_ other: Binding) -> Bool {
            mode == other.mode && configDigest == other.configDigest
                && abs(opening.timeIntervalSince(other.opening)) < 0.001
        }

        var key: String { "\(opening.timeIntervalSinceReferenceDate)|\(mode.rawValue)|\(configDigest)" }
    }

    struct Result: Codable, Equatable, Sendable {
        let binding: Binding
        let startedAt: Date
        let finishedAt: Date
        let checks: [CheckResult]

        var status: Status { checks.map(\.status).max { $0.rank < $1.rank } ?? .ready }

        /// One plain line for the window record and the Preparing view.
        var summary: String {
            let problems = checks.filter { $0.status != .ready }
            guard !problems.isEmpty else { return "All \(checks.count) readiness checks passed" }
            let failed = problems.filter { $0.status == .failed }.count
            let warned = problems.count - failed
            let counts = [failed > 0 ? "\(failed) failed" : nil, warned > 0 ? "\(warned) warning" : nil]
                .compactMap { $0 }.joined(separator: ", ")
            let detail = problems.map { "\($0.title): \($0.reason ?? $0.status.rawValue)" }.joined(separator: "; ")
            return "\(counts). \(detail)"
        }
    }

    /// Live progress, reported as each check starts and finishes.
    struct Progress: Equatable, Sendable {
        let total: Int
        let completed: Int
        let running: [String]
    }

    let checkTimeout: Duration
    let totalTimeout: Duration
    let sleep: @Sendable (Duration) async throws -> Void
    let clock: @Sendable () -> Date

    init(
        checkTimeout: Duration = Self.checkTimeout,
        totalTimeout: Duration = Self.totalTimeout,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.checkTimeout = checkTimeout
        self.totalTimeout = totalTimeout
        self.sleep = sleep
        self.clock = clock
    }

    /// Runs every check at once. Results keep the order of `checks`.
    func run(
        _ checks: [Check],
        binding: Binding,
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async -> Result {
        let started = clock()
        let tracker = Tracker(total: checks.count, report: progress)
        let limit = min(checkTimeout, totalTimeout)
        let results = await withTaskGroup(of: (Int, CheckResult).self) { group in
            for (index, check) in checks.enumerated() {
                group.addTask {
                    tracker.started(check.title)
                    let outcome = await self.race(check, limit: limit)
                    tracker.finished(check.title)
                    return (index, CheckResult(
                        id: check.id, title: check.title, status: outcome.status,
                        reason: outcome.reason, fix: outcome.fix
                    ))
                }
            }
            var collected: [(Int, CheckResult)] = []
            for await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return Result(binding: binding, startedAt: started, finishedAt: clock(), checks: results)
    }

    /// The check races its own time limit. The loser is cancelled and
    /// abandoned, so a check that ignores cancellation cannot hold the run.
    private func race(_ check: Check, limit: Duration) async -> Outcome {
        let gate = OutcomeRace()
        let sleep = self.sleep
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                let work = Task { gate.finish(await check.run()) }
                let timer = Task {
                    do { try await sleep(limit) } catch { return }
                    gate.finish(.failed(
                        "\(check.title) did not answer within \(limit.components.seconds) seconds.",
                        fix: "Check again from Settings > Preparing. If it keeps stalling, restart Wilted."
                    ))
                }
                gate.attach([work, timer])
            }
        } onCancel: {
            gate.finish(.failed("\(check.title) was stopped.", fix: "Check again from Settings > Preparing."))
        }
    }

    /// A digest of everything that changes what readiness means for a window.
    static func configDigest(mode: Mode, settings: WiltedAutomationSettings, labeller: String? = nil) -> String {
        let lines = [
            "mode=\(mode.rawValue)", "model=\(settings.transcriptionModel.rawValue)",
            "precision=\(settings.transcriptionPrecision.rawValue)",
            "transcript=\(settings.transcriptPolicy.rawValue)", "ads=\(settings.removeAds)",
            "labeller=\(labeller ?? "")",
        ]
        return SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// The local probes. Each returns its own plain outcome.
    struct Probes: Sendable {
        var helper: @Sendable () async -> Outcome
        var speechService: @Sendable () async -> Outcome
        var models: @Sendable () async -> Outcome
        var worker: @Sendable () async -> Outcome
        var ffmpeg: @Sendable () async -> Outcome
        var labeller: @Sendable () async -> Outcome
    }

    /// Local adds the speech service and model checks. Cloud skips both and
    /// takes its own checks, which arrive with the Cloud setup.
    static func checks(for mode: Mode, probes: Probes, cloud: [Check] = []) -> [Check] {
        var list = [Check(id: "helper", title: "After-Quit helper", run: probes.helper)]
        if mode == .local {
            list.append(Check(id: "speech-service", title: "Speech service", run: probes.speechService))
            list.append(Check(id: "models", title: "Transcription model", run: probes.models))
        }
        list.append(Check(id: "worker", title: "Speech helper", run: probes.worker))
        list.append(Check(id: "ffmpeg", title: "FFmpeg", run: probes.ffmpeg))
        list.append(Check(id: "labeller", title: "Ad labeller", run: probes.labeller))
        return mode == .cloud ? list + cloud : list
    }
}

/// Resolves a check exactly once, from whichever of work, timer or
/// cancellation comes first.
private final class OutcomeRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<WiltedWindowReadiness.Outcome, Never>?
    private var outcome: WiltedWindowReadiness.Outcome?
    private var tasks: [Task<Void, Never>] = []

    func install(_ continuation: CheckedContinuation<WiltedWindowReadiness.Outcome, Never>) {
        lock.lock()
        if let outcome {
            lock.unlock()
            continuation.resume(returning: outcome)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func attach(_ tasks: [Task<Void, Never>]) {
        lock.lock()
        let finished = outcome != nil
        if !finished { self.tasks = tasks }
        lock.unlock()
        if finished { tasks.forEach { $0.cancel() } }
    }

    func finish(_ result: WiltedWindowReadiness.Outcome) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = result
        let waiting = continuation
        let pending = tasks
        continuation = nil
        tasks = []
        lock.unlock()
        pending.forEach { $0.cancel() }
        waiting?.resume(returning: result)
    }
}

private final class Tracker: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int
    private let report: @Sendable (WiltedWindowReadiness.Progress) -> Void
    private var running: [String] = []
    private var completed = 0

    init(total: Int, report: @escaping @Sendable (WiltedWindowReadiness.Progress) -> Void) {
        self.total = total
        self.report = report
        report(.init(total: total, completed: 0, running: []))
    }

    func started(_ title: String) {
        update { running.append(title) }
    }

    func finished(_ title: String) {
        update {
            running.removeAll { $0 == title }
            completed += 1
        }
    }

    /// Reports under the lock so updates reach the callback in order. The
    /// callback must be quick.
    private func update(_ change: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        change()
        report(WiltedWindowReadiness.Progress(total: total, completed: completed, running: running))
    }
}

/// Live state of a readiness run, for the Preparing view. It only reports.
@MainActor
@Observable
final class WiltedWindowReadinessProgress {
    private(set) var isRunning = false
    private(set) var total = 0
    private(set) var completed = 0
    private(set) var runningTitles: [String] = []
    private(set) var lastResult: WiltedWindowReadiness.Result?

    var statusText: String? {
        isRunning ? "Checking readiness: \(completed) of \(total) done" : nil
    }

    func begin(total: Int) {
        isRunning = true
        self.total = total
        completed = 0
        runningTitles = []
    }

    func apply(_ progress: WiltedWindowReadiness.Progress) {
        guard isRunning, progress.completed >= completed else { return }
        completed = progress.completed
        runningTitles = progress.running
    }

    func finish(_ result: WiltedWindowReadiness.Result?) {
        isRunning = false
        runningTitles = []
        if let result { lastResult = result }
    }
}

/// The newest results, kept so the other process and the opening can reuse a
/// result that still matches. It never holds the lock while checks run.
struct WiltedWindowReadinessStore: Sendable {
    static let fileName = "off-peak-readiness.json"
    static let maximumResults = 8
    private let file: WiltedLockedFile

    init(directory: URL) {
        file = WiltedLockedFile(
            directory: directory, fileName: Self.fileName,
            lockName: WiltedWindowLedger.lockName, maximumBytes: 64 * 1024
        )
    }

    func matching(_ binding: WiltedWindowReadiness.Binding) async throws -> WiltedWindowReadiness.Result? {
        try await file.perform { file in
            try file.withLock { Self.read(file).first { $0.binding.matches(binding) } }
        }
    }

    func save(_ result: WiltedWindowReadiness.Result) async throws {
        try await file.perform { file in
            try file.withLock {
                var results = Self.read(file).filter { !$0.binding.matches(result.binding) }
                results.insert(result, at: 0)
                results = Array(results.prefix(Self.maximumResults))
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try file.write(try encoder.encode(results))
            }
        }
    }

    /// A damaged file reads as empty and the next save replaces it.
    private static func read(_ file: WiltedLockedFile) -> [WiltedWindowReadiness.Result] {
        guard let data = try? file.read(),
              let results = try? JSONDecoder().decode([WiltedWindowReadiness.Result].self, from: data)
        else { return [] }
        return results
    }
}

/// Runs, stores and attaches readiness for Off-peak openings. Both the app
/// controller and the after-Quit helper use it, so the check list, binding
/// and stored result are the same in either process.
@MainActor
final class WiltedWindowReadinessCoordinator {
    typealias Mode = WiltedWindowReadiness.Mode
    typealias CheckFactory = @MainActor (Mode, WiltedAutomationSettings) -> [WiltedWindowReadiness.Check]

    let progress = WiltedWindowReadinessProgress()
    private let directory: URL
    private let engine: WiltedWindowReadiness
    private let store: WiltedWindowReadinessStore
    private let makeChecks: CheckFactory
    private let modeFor: @MainActor (WiltedAutomationSettings) -> Mode
    private let digestFor: @MainActor (Mode, WiltedAutomationSettings) -> String
    private var flights: [String: Task<WiltedWindowReadiness.Result?, Never>] = [:]

    init(
        directory: URL,
        engine: WiltedWindowReadiness = WiltedWindowReadiness(),
        makeChecks: @escaping CheckFactory,
        mode: @escaping @MainActor (WiltedAutomationSettings) -> Mode = { _ in .local },
        digest: @escaping @MainActor (Mode, WiltedAutomationSettings) -> String = {
            WiltedWindowReadiness.configDigest(mode: $0, settings: $1)
        }
    ) {
        self.directory = directory
        self.engine = engine
        self.store = WiltedWindowReadinessStore(directory: directory)
        self.makeChecks = makeChecks
        self.modeFor = mode
        self.digestFor = digest
    }

    func binding(opening: Date, settings: WiltedAutomationSettings) -> WiltedWindowReadiness.Binding {
        let mode = modeFor(settings)
        return .init(opening: opening, mode: mode, configDigest: digestFor(mode, settings))
    }

    /// The pre-window run. A matching stored result is kept, so the app and
    /// the helper do not both run it. Nil means the run was cancelled.
    func runBeforeWindow(
        opening: Date, settings: WiltedAutomationSettings, now: Date
    ) async -> WiltedWindowReadiness.Result? {
        await resolve(binding(opening: opening, settings: settings), settings: settings)
    }

    /// At the opening: reuse the stored result only when it matches this
    /// opening, mode and configuration, otherwise rerun. The result used is
    /// attached to the window record while the opening is still current.
    func ensureForOpening(
        opening: Date,
        settings: WiltedAutomationSettings,
        now: Date,
        isStillCurrent: @MainActor () -> Bool
    ) async -> WiltedWindowReadiness.Result? {
        let binding = binding(opening: opening, settings: settings)
        guard let result = await resolve(binding, settings: settings) else { return nil }
        guard isStillCurrent() else { return result }
        let summary = result.summary
        let mode = binding.mode
        do {
            _ = try await WiltedWindowLedger(directory: directory).perform {
                try $0.open(opening: opening, now: now, transcriptionMode: mode, readinessSummary: summary)
            }
        } catch {
            WiltedWindowLedger.logger.error("window readiness attach failed")
        }
        return result
    }

    /// Cancels any running check. A cancelled run stores nothing.
    func cancelAll() {
        flights.values.forEach { $0.cancel() }
    }

    private func resolve(
        _ binding: WiltedWindowReadiness.Binding, settings: WiltedAutomationSettings
    ) async -> WiltedWindowReadiness.Result? {
        if let stored = try? await store.matching(binding) { return stored }
        if let running = flights[binding.key] { return await running.value }
        let task = Task { @MainActor [self] () -> WiltedWindowReadiness.Result? in
            let progress = self.progress
            let checks = makeChecks(binding.mode, settings)
            progress.begin(total: checks.count)
            let result = await engine.run(checks, binding: binding) { update in
                Task { @MainActor in progress.apply(update) }
            }
            guard !Task.isCancelled else {
                progress.finish(nil)
                return nil
            }
            do { try await store.save(result) } catch {
                WiltedWindowLedger.logger.error("window readiness save failed")
            }
            progress.finish(result)
            let problems = result.checks.filter { $0.status != .ready }.count
            WiltedWindowLedger.logger.notice(
                "window readiness opening=\(binding.opening.timeIntervalSince1970, privacy: .public) mode=\(binding.mode.rawValue, privacy: .public) status=\(result.status.rawValue, privacy: .public) problems=\(problems, privacy: .public)"
            )
            return result
        }
        flights[binding.key] = task
        let result = await task.value
        flights[binding.key] = nil
        return result
    }
}
