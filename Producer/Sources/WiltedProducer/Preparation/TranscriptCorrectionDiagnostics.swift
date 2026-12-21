import Foundation

/// Fixed categories for one cloud correction request. Values come only from
/// typed failures and the correction parser, never from error text.
enum TranscriptCorrectionRequestOutcome: String, Equatable, Sendable {
    case usable
    case invalid
    case keyRejected = "key-rejected"
    case usageLimit = "usage-limit"
    case rateLimited = "rate-limited"
    case modelUnavailable = "model-unavailable"
    case pending
    case cancelled
    case temporary

    init(_ failure: LabellerFailure) {
        switch failure {
        case .rateLimited: self = .rateLimited
        case .temporary: self = .temporary
        case .keyRejected: self = .keyRejected
        case .modelUnavailable: self = .modelUnavailable
        case .usageLimit: self = .usageLimit
        case .unusableAnswer: self = .invalid
        case .commandLineToolUnavailable, .toolsNotDisableable: self = .temporary
        }
    }
}

/// Optional observer attached only to transcript correction requests. Nil for
/// every other request, so ad labelling callbacks and transports stay unchanged.
struct LabellerRequestObserver: Sendable {
    /// Cumulative standard-output bytes as the OpenCode child reads them.
    let onOutputBytes: @Sendable (Int) -> Void
    /// The typed OpenCode child outcome, reported before parsing and cleanup.
    let onProcessOutcome: @Sendable (OpenCodeChildOutcome) -> Void
    /// Marks a monitored OpenCode child before its process is launched.
    let onMonitoringStarted: @Sendable () -> Void

    init(
        onOutputBytes: @escaping @Sendable (Int) -> Void,
        onProcessOutcome: @escaping @Sendable (OpenCodeChildOutcome) -> Void,
        onMonitoringStarted: @escaping @Sendable () -> Void = {}
    ) {
        self.onOutputBytes = onOutputBytes
        self.onProcessOutcome = onProcessOutcome
        self.onMonitoringStarted = onMonitoringStarted
    }
}

/// Per-sender context supplied by an attempt to a cloud correction request.
struct TranscriptCorrectionRequestContext: Sendable {
    let markStarted: @Sendable () -> Int
    let observer: LabellerRequestObserver
    let onProgressBytes: @Sendable (Int) -> Void
}

/// The attempt-local bookkeeping for the two possible cloud correction
/// requests. Every mutation is lock-protected; freezing produces an immutable
/// value snapshot, so late starts, output, cleanup and replies cannot change it.
final class TranscriptCorrectionDiagnostics: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        struct Request: Equatable, Sendable {
            enum Transport: String, Equatable, Sendable {
                case launchFailed = "launch-failed"
                case timeout
                case overflow
                case exitZero = "exit-zero"
                case exitNonzero = "exit-nonzero"
                case cancelled

                init(_ outcome: OpenCodeChildOutcome) {
                    switch outcome {
                    case .exited(let status): self = status == 0 ? .exitZero : .exitNonzero
                    case .launchFailed: self = .launchFailed
                    case .timedOut: self = .timeout
                    case .overflow: self = .overflow
                    case .cancelled: self = .cancelled
                    }
                }
            }

            let ordinal: Int
            let outcome: TranscriptCorrectionRequestOutcome?
            let elapsedMilliseconds: Int
            let firstOutputMilliseconds: Int?
            let lastOutputMilliseconds: Int?
            let byteCount: Int?
            let transport: Transport?

            /// Compact ASCII summary with fixed keys. `unknown` is distinct
            /// from a real zero in every numeric or categorical slot.
            var evidenceValue: String {
                let pairs: [(String, String)] = [
                    ("outcome", outcome?.rawValue ?? "unknown"),
                    ("elapsed", String(Self.bounded(elapsedMilliseconds))),
                    ("first", firstOutputMilliseconds.map { String(Self.bounded($0)) } ?? "unknown"),
                    ("last", lastOutputMilliseconds.map { String(Self.bounded($0)) } ?? "unknown"),
                    ("bytes", byteCount.map { String(Self.bounded($0)) } ?? "unknown"),
                    ("transport", transport?.rawValue ?? "unknown"),
                ]
                return pairs.map { "\($0.0)=\($0.1)" }.joined(separator: ";")
            }

            private static func bounded(_ value: Int) -> Int { max(0, value) }
        }

        let requests: [Request]

        static let empty = Snapshot(requests: [])
        var requestCount: Int { requests.count }
        /// Only actual starts appear, named by their markStarted ordinal.
        var requestFields: [String: String] {
            var fields: [String: String] = [:]
            for request in requests where (1...2).contains(request.ordinal) {
                fields["request\(request.ordinal)"] = request.evidenceValue
            }
            return fields
        }
    }

    private struct RequestState {
        let ordinal: Int
        let startedAt: ContinuousClock.Instant
        var outcome: TranscriptCorrectionRequestOutcome?
        var acceptedElapsedMilliseconds: Int?
        var firstOutputMilliseconds: Int?
        var lastOutputMilliseconds: Int?
        var byteCount: Int?
        var transport: Snapshot.Request.Transport?
    }

    private let lock = NSLock()
    private var frozenSnapshot: Snapshot?
    private var nextOrdinal = 0
    private var requests = [RequestState?](repeating: nil, count: 2)

    /// Records the actual start of one sender slot and returns its ordinal.
    /// Reversed starts bind each ordinal to the slot that called, not its index.
    /// Returns zero after freezing so callers can suppress a late start event.
    func markStarted(index: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard frozenSnapshot == nil, requests.indices.contains(index) else { return 0 }
        if let existing = requests[index] { return existing.ordinal }
        nextOrdinal += 1
        requests[index] = RequestState(ordinal: nextOrdinal, startedAt: .now)
        return nextOrdinal
    }

    /// Records cumulative output bytes observed by either progress path.
    func recordOutput(index: Int, bytes: Int) {
        recordCumulativeOutput(index: index, bytes: bytes)
    }

    /// Records `LabellerProgress.bytesReceived` from a sender as it arrives.
    func recordProgress(index: Int, bytes: Int) {
        recordCumulativeOutput(index: index, bytes: bytes)
    }

    /// A CLI monitoring start distinguishes a silent monitored child from a
    /// sender that has not exposed any byte count.
    func recordMonitoringStarted(index: Int) {
        lock.lock(); defer { lock.unlock() }
        guard frozenSnapshot == nil, requests.indices.contains(index),
              var state = requests[index], state.transport == nil,
              state.acceptedElapsedMilliseconds == nil else { return }
        if state.byteCount == nil { state.byteCount = 0 }
        requests[index] = state
    }

    private func recordCumulativeOutput(index: Int, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        guard frozenSnapshot == nil, bytes >= 0, requests.indices.contains(index),
              var state = requests[index], state.transport == nil,
              state.acceptedElapsedMilliseconds == nil else { return }
        if let previous = state.byteCount {
            guard bytes > previous else { return }
        } else if bytes == 0 {
            state.byteCount = 0
            requests[index] = state
            return
        }
        let elapsed = Self.milliseconds(from: state.startedAt, to: .now)
        if state.firstOutputMilliseconds == nil { state.firstOutputMilliseconds = elapsed }
        state.lastOutputMilliseconds = elapsed
        state.byteCount = bytes
        requests[index] = state
    }

    /// Records the typed child outcome. A reported outcome with no output
    /// activity makes the zero byte count known while first/last stay unknown.
    func recordProcessOutcome(index: Int, outcome: OpenCodeChildOutcome) {
        lock.lock(); defer { lock.unlock() }
        guard frozenSnapshot == nil, requests.indices.contains(index),
              var state = requests[index] else { return }
        guard state.acceptedElapsedMilliseconds == nil else { return }
        if state.transport == nil { state.transport = Snapshot.Request.Transport(outcome) }
        if state.byteCount == nil { state.byteCount = 0 }
        requests[index] = state
    }

    /// Accepts a reply's typed outcome. Only the attempt actor calls this,
    /// after its cutoff check and only while it is still running.
    func recordAcceptedReply(index: Int, outcome: TranscriptCorrectionRequestOutcome?) {
        lock.lock(); defer { lock.unlock() }
        guard frozenSnapshot == nil, requests.indices.contains(index),
              var state = requests[index], state.acceptedElapsedMilliseconds == nil else { return }
        state.acceptedElapsedMilliseconds = Self.milliseconds(from: state.startedAt, to: .now)
        state.outcome = outcome
        requests[index] = state
    }

    /// Freezes and returns the value snapshot once. Later events are ignored.
    func freeze() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        if let frozenSnapshot { return frozenSnapshot }
        let now = ContinuousClock.now
        let snapshot = Snapshot(requests: requests.compactMap { state -> Snapshot.Request? in
            guard let state else { return nil }
            return Snapshot.Request(
                ordinal: state.ordinal,
                outcome: state.acceptedElapsedMilliseconds == nil ? .pending : state.outcome,
                elapsedMilliseconds: state.acceptedElapsedMilliseconds
                    ?? Self.milliseconds(from: state.startedAt, to: now),
                firstOutputMilliseconds: state.firstOutputMilliseconds,
                lastOutputMilliseconds: state.lastOutputMilliseconds,
                byteCount: state.byteCount,
                transport: state.transport)
        }.sorted { $0.ordinal < $1.ordinal })
        frozenSnapshot = snapshot
        return snapshot
    }

    private static func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Int {
        let components = start.duration(to: end).components
        guard components.seconds >= 0 else { return 0 }
        let (secondsMilliseconds, overflow) = components.seconds.multipliedReportingOverflow(by: 1_000)
        if overflow { return Int.max }
        let attosecondMilliseconds = components.attoseconds / 1_000_000_000_000_000
        let (total, sumOverflow) = secondsMilliseconds.addingReportingOverflow(attosecondMilliseconds)
        if sumOverflow { return Int.max }
        return Int(max(0, total))
    }
}
