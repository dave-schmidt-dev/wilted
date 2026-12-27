import Foundation
import WiltedProducer

/// Settles the Cloud jobs a previous launch left unfinished.
///
/// Quit kills the worker at once (W-INV-019), so its Cloud execution can still
/// be running and its reservation is still at worst case. At the next launch,
/// for each unsettled reservation, this describes the recorded execution,
/// cancels it if it still runs, settles the cost from the execution's own start
/// and completion times, and deletes its `in/` and `out/` objects. A
/// reservation that never showed a started job is released. A succeeded execution's
/// `out/` object is its paid result: it is kept until the transcript is saved, so a
/// retry can reuse it (W-INV-053); only `in/` goes. Every `gcloud` call
/// is bounded, the pass is bounded, and a missing `gcloud` or an invalid
/// configuration leaves every reservation at its worst case for the next launch.
/// Nothing here logs a configuration value, an account or a token.
struct WiltedCloudReconciler: Sendable {
    static let callTimeout: TimeInterval = 15
    /// `executions cancel` returns only once the execution has stopped, which took over 15 s live.
    static let cancelTimeout: TimeInterval = 60
    static let passTimeout: TimeInterval = 120
    /// After this long an unnamed job is past the longest possible run (3 h task timeout plus margin).
    static let unnamedJobExpiry: TimeInterval = TimeInterval(WiltedCloudPricing.taskTimeoutCapSeconds) + 3_600

    /// What a pass did, by count.
    struct Outcome: Equatable, Sendable {
        var settled = 0
        var cancelled = 0
        var released = 0
        /// Left at worst case, to try again at the next launch.
        var deferred = 0
        var objectsDeleted = 0
    }

    let directory: URL
    let configURL: URL
    let runner: WiltedGcloudRunner
    /// Only reservations made before this instant belong to an earlier launch.
    let reservedBefore: Date
    /// Episodes whose run is live in this process or another, never touched.
    let liveEpisodeIDs: Set<String>
    /// When set, only this episode's reservations are looked at (the retry reconcile).
    let onlyEpisodeID: String?
    /// False for the retry reconcile: it settles an execution that has ended, but never
    /// cancels one that still runs (a running job is never resubmitted over).
    let cancelsRunning: Bool
    /// A plain, value-free status line for the log.
    let status: @Sendable (String) -> Void
    let now: @Sendable () -> Date

    init(
        directory: URL, configURL: URL, runner: @escaping WiltedGcloudRunner,
        reservedBefore: Date = Date(), liveEpisodeIDs: Set<String> = [], onlyEpisodeID: String? = nil,
        cancelsRunning: Bool = true, status: @escaping @Sendable (String) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.configURL = configURL
        self.runner = runner
        self.reservedBefore = reservedBefore
        self.liveEpisodeIDs = liveEpisodeIDs
        self.onlyEpisodeID = onlyEpisodeID
        self.cancelsRunning = cancelsRunning
        self.status = status
        self.now = now
    }

    @discardableResult
    func reconcile() async -> Outcome {
        var outcome = Outcome()
        let ledger = WiltedCloudSpendLedger(directory: directory)
        guard FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(WiltedCloudSpendLedger.fileName).path),
              let entries = try? await ledger.entries(now: now()) else { return outcome }
        let pending = entries.filter {
            $0.isTranscribe && !$0.isSettled && $0.reservedAt < reservedBefore
                && !liveEpisodeIDs.contains($0.episodeID)
                && (onlyEpisodeID == nil || $0.episodeID == onlyEpisodeID)
        }
        guard !pending.isEmpty else { return outcome }
        status("Checking \(pending.count) unfinished Cloud job\(pending.count == 1 ? "" : "s") from last time")
        let deadline = now().addingTimeInterval(Self.passTimeout)
        let config = PodcastCloudTranscriptionConfig.load(from: configURL)
        var gcloudMissing = false

        for entry in pending {
            // Nothing says a job ever started: nothing was spent.
            guard entry.jobStartedAt != nil || entry.executionName != nil || entry.requestID != nil else {
                if (try? await ledger.release(id: entry.id, now: now())) != nil { outcome.released += 1 }
                continue
            }
            let namedExecution = entry.executionName.flatMap {
                $0.wholeMatch(of: #/[a-z][a-z0-9-]{0,62}/#) != nil ? $0 : nil
            }
            // After the longest run, a retry can still look up an unnamed job
            // by request ID. Only legacy entries without that identity expire here.
            if namedExecution == nil, let config, !gcloudMissing, now() < deadline,
               now().timeIntervalSince(entry.reservedAt) > Self.unnamedJobExpiry {
                let call: ([String]) async -> WiltedGcloudResponse = { arguments in
                    let remaining = deadline.timeIntervalSince(now())
                    guard remaining > 0 else { return .timedOut }
                    return await runner(arguments, min(Self.callTimeout, remaining))
                }
                let recoverable = entry.isUnconfirmed && Self.hasRecoverableResult(entry)
                outcome.objectsDeleted += await deleteObjects(
                    requestID: entry.requestID, config: config, keepResult: recoverable, call: call)
                if recoverable {
                    outcome.deferred += 1
                    continue
                }
                let worstSeconds = entry.worstCaseUSD / WiltedCloudPricing.usdPerExecutionSecond
                if (try? await ledger.settle(
                    id: entry.id, seconds: worstSeconds, executionName: "unknown", now: now())) != nil {
                    outcome.settled += 1
                }
                continue
            }
            guard let config, !gcloudMissing, let name = namedExecution,
                  now() < deadline else {
                outcome.deferred += 1
                continue
            }
            let bounded: ([String], TimeInterval) async -> WiltedGcloudResponse = { arguments, limit in
                let remaining = deadline.timeIntervalSince(now())
                guard remaining > 0 else { return .timedOut }
                return await runner(arguments, min(limit, remaining))
            }
            let call: ([String]) async -> WiltedGcloudResponse = { await bounded($0, Self.callTimeout) }
            let described = await call([
                "run", "jobs", "executions", "describe", name, "--region", config.region,
                "--project", config.project, "--format=json",
            ])
            let execution: Execution
            switch described {
            case .notInstalled:
                gcloudMissing = true
                outcome.deferred += 1
                continue
            case let .finished(statusCode, stdout, stderr):
                if statusCode == 0, let parsed = Execution.parse(stdout) {
                    execution = parsed
                } else {
                    // A missing description tells us nothing about the stored result.
                    if statusCode != 0, Self.isNotFound(stderr) {
                        outcome.objectsDeleted += await deleteObjects(
                            requestID: entry.requestID, config: config,
                            keepResult: entry.isPaidUnsaved || Self.hasRecoverableResult(entry), call: call)
                    }
                    outcome.deferred += 1
                    continue
                }
            case .timedOut:
                outcome.deferred += 1
                continue
            }

            var seconds = execution.seconds
            if !execution.isFinished, !cancelsRunning, execution.completedFlag != "False" {
                outcome.deferred += 1
                continue
            }
            if !execution.isFinished {
                let cancelResponse = await bounded([
                    "run", "jobs", "executions", "cancel", name, "--region", config.region,
                    "--project", config.project, "--quiet",
                ], Self.cancelTimeout)
                if case .finished(0, _, _) = cancelResponse {
                    outcome.cancelled += 1
                    status("Cancelled a Cloud job that was still running")
                    if let start = execution.startedAt { seconds = max(0, now().timeIntervalSince(start)) }
                } else if execution.completedFlag != "False" {
                    // Still running and not cancelled: leave it for the next launch.
                    outcome.deferred += 1
                    continue
                }
                // `Completed=False` and nothing left to cancel: it already ended.
            }
            let succeeded = execution.succeeded || entry.succeeded == true
            // A succeeded execution wrote a paid result; keep it until the transcript is saved.
            let keepResult = entry.saved != true && succeeded
            let requestID = entry.requestID ?? execution.requestID
            outcome.objectsDeleted += await deleteObjects(
                requestID: requestID, config: config, keepResult: keepResult, call: call)
            if let requestID, entry.requestID == nil {
                try? await ledger.annotate(
                    id: entry.id, note: WiltedCloudJobNote(executionName: nil, requestID: requestID), now: now())
            }
            // Missing timestamps affect the charge, never the evidence of success.
            let billedSeconds = seconds ?? entry.worstCaseUSD / WiltedCloudPricing.usdPerExecutionSecond
            if (try? await ledger.settle(
                id: entry.id, seconds: billedSeconds, executionName: name,
                succeeded: succeeded ? true : nil, now: now())) != nil {
                outcome.settled += 1
            }
            await recordWindow(entry, seconds: seconds)
        }
        status("Cloud reconcile: settled \(outcome.settled), cancelled \(outcome.cancelled), "
            + "released \(outcome.released), left \(outcome.deferred)")
        return outcome
    }

    // MARK: Objects and the window record

    /// A retry needs all three identifiers to recover a result for the same audio and image.
    private static func hasRecoverableResult(_ entry: WiltedCloudSpendEntry) -> Bool {
        guard entry.saved != true, entry.succeeded != false,
              let requestID = entry.requestID,
              UUID(uuidString: requestID) != nil,
              let sourceHash = entry.sourceHash,
              !sourceHash.isEmpty, sourceHash.count <= 128,
              sourceHash.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }),
              let digest = entry.imageDigest,
              digest.wholeMatch(of: #/sha256:[0-9a-f]{64}/#) != nil else { return false }
        return true
    }

    /// Deletes `in/<id>.raw` and, unless `keepResult`, `out/<id>.json`; an object that is
    /// already gone is fine.
    private func deleteObjects(
        requestID: String?, config: PodcastCloudTranscriptionConfig, keepResult: Bool = false,
        call: ([String]) async -> WiltedGcloudResponse
    ) async -> Int {
        guard let requestID, requestID.wholeMatch(of: #/[0-9A-Fa-f-]{36}/#) != nil else { return 0 }
        var deleted = 0
        for object in keepResult ? ["in/\(requestID).raw"] : ["in/\(requestID).raw", "out/\(requestID).json"] {
            let response = await call([
                "storage", "rm", "gs://\(config.bucket)/\(object)", "--project", config.project, "--quiet",
            ])
            if case .finished(0, _, _) = response { deleted += 1 }
        }
        return deleted
    }

    /// Marks the episode abandoned by the quit in its window, unless it already finished.
    private func recordWindow(_ entry: WiltedCloudSpendEntry, seconds: Double?) async {
        guard let opening = entry.windowOpening else { return }
        let existing = (try? WiltedWindowLedger(directory: directory).current(opening: opening))?
            .episodes.first { $0.itemID == entry.episodeID }
        if existing?.outcome == .prepared { return }
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: directory, opening: opening, itemID: entry.episodeID,
            title: existing?.title ?? "Episode", startedAt: existing?.startedAt, finishedAt: now(),
            outcome: .abandoned, failureReason: "quit",
            cloudExecutionSeconds: seconds, estimatedUSD: seconds.map(WiltedCloudPricing.settledUSD),
            // Only admitted Cloud executions reach the reconciler, so the run it settles was Cloud.
            location: .cloud
        )
    }

    static func isNotFound(_ stderr: String) -> Bool {
        let text = stderr.lowercased()
        return text.contains("not found") || text.contains("not_found") || text.contains("no such object")
            || text.contains("does not exist")
    }

    // MARK: A described execution

    struct Execution: Equatable, Sendable {
        var startedAt: Date?
        var completedAt: Date?
        var completedFlag: String?
        var requestID: String?
        /// `Completed=True` with at least one succeeded task and no failed or cancelled one.
        var succeeded = false

        /// Finished only with a completion time or `Completed=True`. A running
        /// execution reports `Unknown`; a `False` without a completion time is
        /// treated as possibly running, so it gets a cancel attempt first.
        var isFinished: Bool { completedAt != nil || completedFlag == "True" }
        var seconds: Double? {
            guard let startedAt, let completedAt, completedAt >= startedAt else { return nil }
            return completedAt.timeIntervalSince(startedAt)
        }

        /// Reads `gcloud run jobs executions describe --format=json`.
        static func parse(_ text: String) -> Execution? {
            guard text.utf8.count <= 262_144,
                  let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  let status = root["status"] as? [String: Any] else { return nil }
            var execution = Execution()
            execution.startedAt = (status["startTime"] as? String).flatMap(date)
            execution.completedAt = (status["completionTime"] as? String).flatMap(date)
            let conditions = status["conditions"] as? [[String: Any]] ?? []
            execution.completedFlag = conditions.first { $0["type"] as? String == "Completed" }?["status"] as? String
            execution.requestID = requestID(in: root, depth: 0)
            // Cloud Run omits a count that is zero, so an absent count is 0.
            func count(_ key: String) -> Int { (status[key] as? NSNumber)?.intValue ?? 0 }
            execution.succeeded = execution.completedFlag == "True"
                && count("succeededCount") >= 1 && count("failedCount") == 0 && count("cancelledCount") == 0
            return execution
        }

        /// The first container argument, which the worker sets to the request ID.
        private static func requestID(in value: Any, depth: Int) -> String? {
            guard depth < 10 else { return nil }
            if let object = value as? [String: Any] {
                if let args = object["args"] as? [String], let first = args.first,
                   first.wholeMatch(of: #/[0-9A-Fa-f-]{36}/#) != nil { return first }
                for child in object.values { if let found = requestID(in: child, depth: depth + 1) { return found } }
            } else if let array = value as? [Any] {
                for child in array { if let found = requestID(in: child, depth: depth + 1) { return found } }
            }
            return nil
        }

        /// RFC 3339 with any number of fractional digits.
        static func date(_ text: String) -> Date? {
            let parts = text.split(separator: ".", maxSplits: 1)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            guard let head = parts.first else { return nil }
            guard parts.count == 2 else { return formatter.date(from: text) }
            let digits = parts[1].prefix { $0.isNumber }
            let tail = parts[1].dropFirst(digits.count)
            guard let whole = formatter.date(from: String(head) + String(tail)),
                  let fraction = Double("0." + digits) else { return nil }
            return whole.addingTimeInterval(fraction)
        }
    }
}
