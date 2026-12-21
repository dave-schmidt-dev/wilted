import Foundation
import os

/// A fixed-shape, content-free account of one preparation worker failure.
///
/// It is the only description of a failure that is logged at `.error` with
/// `.public` fields, so it reaches the rotating private Mac log. Everything in
/// it is a bounded enum, a number, or a UUID: never a transcript, a reply, a
/// URL, a path or any worker stderr. The stderr tail stays at `.debug` with
/// `.private` privacy in the runner.
struct PreparationWorkerFailureSummary: Equatable, Sendable {
    /// Why the worker run failed. The raw values are stable log vocabulary.
    enum Category: String, CaseIterable, Sendable {
        /// The worker exited without writing a result.
        case noOutput = "no-output"
        /// The run was cancelled or stopped by the app quitting.
        case interrupted = "interrupted"
        /// The worker process could not be started or leased.
        case launchFailed = "launch-failed"
        /// The run exceeded its time limit and was stopped.
        case timedOut = "timed-out"
        /// The worker reported or caused a failure of its own.
        case workerError = "worker-error"

        /// Worker failure codes this category stands for, as they appear in
        /// the runner or worker source. Interruption and timeout are signalled
        /// by error cases, not by a code string, so they have none.
        var failureCodes: [String] {
            switch self {
            case .noOutput: ["no-output"]
            case .launchFailed: ["worker-lease"]
            case .workerError: ["worker-failed", "bad-request", "worker-cleanup"]
            case .interrupted, .timedOut: []
            }
        }
    }

    let category: Category
    /// The request's UUID in lowercase, or nil when none was given or it was not a UUID.
    let requestID: String?
    /// The worker's exit status, or nil when it never ran to an exit.
    let exitStatus: Int32?
    let elapsedSeconds: Double

    init(category: Category, requestID: String?, exitStatus: Int32?, elapsedSeconds: Double) {
        self.category = category
        self.requestID = requestID.flatMap { UUID(uuidString: $0) }?.uuidString.lowercased()
        self.exitStatus = exitStatus
        self.elapsedSeconds = max(0, elapsedSeconds)
    }

    /// The request's `requestID` when it is a UUID string, else nil.
    static func requestID(in request: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let value = object["requestID"] as? String else { return nil }
        return UUID(uuidString: value)?.uuidString.lowercased()
    }

    /// Plain text of the summary, the same fields the log line carries.
    var renderedText: String {
        let status = exitStatus.map(String.init) ?? "none"
        let seconds = String(format: "%.1f", elapsedSeconds)
        return "worker failed category=\(category.rawValue) request=\(requestID ?? "none") "
            + "exit=\(status) elapsed=\(seconds)s"
    }

    /// Logs the summary once at `.error` with every field `.public`.
    func log(to logger: Logger) {
        let category = category.rawValue
        let request = requestID ?? "none"
        let status = exitStatus.map(Int.init) ?? -1
        let seconds = elapsedSeconds
        logger.error("""
            worker failed category=\(category, privacy: .public) request=\(request, privacy: .public) \
            exit=\(status, privacy: .public) elapsed=\(seconds, format: .fixed(precision: 1), privacy: .public)s
            """)
    }
}
