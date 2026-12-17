import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// Controlled cloud correction sender: tags each actual request as it starts,
/// holds its reply until the test releases it, and exposes the attached
/// observer for activity, process outcome, failures and late events.
actor ControlledCorrectionSender: LabellerSending {
    private var nextTag = 0
    private var startedTags: [Int] = []
    private var returnedTags: [Int] = []
    private var observers: [Int: LabellerRequestObserver] = [:]
    private var pending: [Int: CheckedContinuation<LabellerResponse, Error>] = [:]
    private var correctionCalls = 0

    var callCount: Int { correctionCalls }

    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        guard request.prompt.hasPrefix(TranscriptCorrection.instruction) else {
            onRequestStarted()
            throw LabellerFailure.temporary
        }
        nextTag += 1
        let tag = nextTag
        correctionCalls += 1
        onRequestStarted()
        observers[tag] = request.observer
        startedTags.append(tag)
        let response: LabellerResponse = try await withCheckedThrowingContinuation { continuation in
            pending[tag] = continuation
        }
        returnedTags.append(tag)
        return response
    }

    func waitForStarts(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while startedTags.count < count && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return startedTags.count >= count
    }

    func waitForReturns(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while returnedTags.count < count && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return returnedTags.count >= count
    }

    func emitOutput(tag: Int, bytes: Int) { observers[tag]?.onOutputBytes(bytes) }
    func emitOutcome(tag: Int, outcome: OpenCodeChildOutcome) { observers[tag]?.onProcessOutcome(outcome) }

    func complete(tag: Int, text: String) {
        guard let continuation = pending.removeValue(forKey: tag) else { return }
        continuation.resume(returning: LabellerResponse(text: text, usage: LabellerUsage()))
    }

    func fail(tag: Int, error: any Error) {
        guard let continuation = pending.removeValue(forKey: tag) else { return }
        continuation.resume(throwing: error)
    }

    func fail(tag: Int, failure: LabellerFailure) {
        fail(tag: tag, error: failure)
    }
}

/// A sender fake that reports only the existing LabellerProgress callback.
/// It deliberately never calls the request's optional observer.
actor ProgressOnlyCorrectionSender: LabellerSending {
    private let progressByTag: [[Int]]
    private var nextTag = 0
    private var startedTags: [Int] = []
    private var returnedTags: [Int] = []
    private var progressCallbacks: [Int: @Sendable (LabellerProgress) -> Void] = [:]
    private var pending: [Int: CheckedContinuation<LabellerResponse, Never>] = [:]

    init(progressByTag: [[Int]]) { self.progressByTag = progressByTag }

    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        guard request.prompt.hasPrefix(TranscriptCorrection.instruction) else {
            onRequestStarted()
            throw LabellerFailure.temporary
        }
        nextTag += 1
        let tag = nextTag
        onRequestStarted()
        progressCallbacks[tag] = onProgress
        let values = tag <= progressByTag.count ? progressByTag[tag - 1] : []
        for bytes in values {
            onProgress(LabellerProgress(bytesReceived: bytes, answerCharacters: 0))
        }
        startedTags.append(tag)
        let response = await withCheckedContinuation { pending[tag] = $0 }
        returnedTags.append(tag)
        return response
    }

    func waitForStarts(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while startedTags.count < count && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return startedTags.count >= count
    }

    func waitForReturns(_ count: Int, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while returnedTags.count < count && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return returnedTags.count >= count
    }

    func emitProgress(tag: Int, bytes: Int) {
        progressCallbacks[tag]?(LabellerProgress(bytesReceived: bytes, answerCharacters: 0))
    }

    func complete(tag: Int, text: String) {
        guard let continuation = pending.removeValue(forKey: tag) else { return }
        continuation.resume(returning: LabellerResponse(text: text, usage: LabellerUsage()))
    }
}

/// Counts ad and correction sends and defers the ad check on its first request.
final class DeferralSender: LabellerSending, @unchecked Sendable {
    private let lock = NSLock()
    private var adRequests = 0
    private var correctionRequests = 0
    var adCount: Int { lock.withLock { adRequests } }
    var correctionCount: Int { lock.withLock { correctionRequests } }

    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        onRequestStarted()
        if request.prompt.hasPrefix(TranscriptCorrection.instruction) {
            lock.withLock { correctionRequests += 1 }
            return LabellerResponse(text: #"{"replace":[]}"#, usage: LabellerUsage())
        }
        lock.withLock { adRequests += 1 }
        throw LabellerFailure.rateLimited(retryAfter: 120)
    }
}

func diagnosticsFields(_ value: String) -> [String: String] {
    var fields: [String: String] = [:]
    for part in value.split(separator: ";") {
        guard let equals = part.firstIndex(of: "=") else { continue }
        fields[String(part[..<equals])] = String(part[part.index(after: equals)...])
    }
    return fields
}

extension PodcastPreparationPipelineTests {
    @Test func diagnosticsValueIsCompactAsciiAndBoundedAtExtremes() {
        let maximum = TranscriptCorrectionDiagnostics.Snapshot.Request(
            ordinal: 1, outcome: .modelUnavailable, elapsedMilliseconds: Int.max,
            firstOutputMilliseconds: Int.max, lastOutputMilliseconds: Int.max,
            byteCount: Int.max, transport: .exitNonzero)
        let value = maximum.evidenceValue
        let isASCII = value.unicodeScalars.allSatisfy { $0.isASCII }
        #expect(isASCII)
        #expect(value.count <= 256)
        #expect(diagnosticsFields(value) == [
            "outcome": "model-unavailable",
            "elapsed": String(Int.max),
            "first": String(Int.max),
            "last": String(Int.max),
            "bytes": String(Int.max),
            "transport": "exit-nonzero",
        ])
        let unknown = TranscriptCorrectionDiagnostics.Snapshot.Request(
            ordinal: 2, outcome: nil, elapsedMilliseconds: 0,
            firstOutputMilliseconds: nil, lastOutputMilliseconds: nil,
            byteCount: 0, transport: nil)
        #expect(diagnosticsFields(unknown.evidenceValue) == [
            "outcome": "unknown",
            "elapsed": "0",
            "first": "unknown",
            "last": "unknown",
            "bytes": "0",
            "transport": "unknown",
        ])
        let snapshot = TranscriptCorrectionDiagnostics.Snapshot(requests: [maximum, unknown])
        #expect(snapshot.requestCount == 2)
        #expect(Set(snapshot.requestFields.keys) == ["request1", "request2"])
        #expect(snapshot.requestFields.allSatisfy { $0.key.count <= 64 && $0.value.count <= 256 })

        let transports: [(OpenCodeChildOutcome, String)] = [
            (.exited(0), "exit-zero"),
            (.exited(3), "exit-nonzero"),
            (.launchFailed, "launch-failed"),
            (.timedOut, "timeout"),
            (.overflow, "overflow"),
            (.cancelled, "cancelled"),
        ]
        #expect(Set(transports.map(\.1)).count == 6)
        for (outcome, token) in transports {
            #expect(TranscriptCorrectionDiagnostics.Snapshot.Request.Transport(outcome).rawValue == token)
        }
    }

    @Test func diagnosticsFreezeIgnoresLateStartActivityOutcomeAndReplies() throws {
        let diagnostics = TranscriptCorrectionDiagnostics()
        #expect(diagnostics.markStarted(index: 1) == 1)
        diagnostics.recordOutput(index: 1, bytes: 5)
        diagnostics.recordOutput(index: 1, bytes: 3)
        diagnostics.recordProcessOutcome(index: 1, outcome: .exited(1))
        diagnostics.recordAcceptedReply(index: 1, outcome: .usable)
        diagnostics.recordProgress(index: 1, bytes: 999)
        let frozen = diagnostics.freeze()
        #expect(frozen.requestCount == 1)
        let fields = diagnosticsFields(frozen.requestFields["request1"] ?? "")
        #expect(fields["outcome"] == "usable")
        #expect(fields["bytes"] == "5")
        #expect(fields["transport"] == "exit-nonzero")
        let firstOutput = try #require(Int(fields["first"] ?? ""))
        let lastOutput = try #require(Int(fields["last"] ?? ""))
        #expect(firstOutput <= lastOutput)
        #expect(frozen.requestFields["request2"] == nil)

        diagnostics.recordOutput(index: 1, bytes: 999)
        diagnostics.recordProcessOutcome(index: 1, outcome: .exited(0))
        diagnostics.recordAcceptedReply(index: 1, outcome: .temporary)
        #expect(diagnostics.markStarted(index: 0) == 0)
        #expect(diagnostics.freeze() == frozen)
        #expect(diagnostics.freeze().requestFields["request1"]?.contains("bytes=999") == false)
        #expect(diagnostics.freeze().requestFields["request2"] == nil)

        let monitored = TranscriptCorrectionDiagnostics()
        #expect(monitored.markStarted(index: 0) == 1)
        monitored.recordMonitoringStarted(index: 0)
        let monitoredFields = diagnosticsFields(monitored.freeze().requestFields["request1"] ?? "")
        #expect(monitoredFields["outcome"] == "pending")
        #expect(monitoredFields["first"] == "unknown")
        #expect(monitoredFields["last"] == "unknown")
        #expect(monitoredFields["bytes"] == "0")
        #expect(monitoredFields["transport"] == "unknown")

        let observedZero = TranscriptCorrectionDiagnostics()
        #expect(observedZero.markStarted(index: 0) == 1)
        observedZero.recordProgress(index: 0, bytes: 0)
        let zeroFields = diagnosticsFields(observedZero.freeze().requestFields["request1"] ?? "")
        #expect(zeroFields["outcome"] == "pending")
        #expect(zeroFields["first"] == "unknown")
        #expect(zeroFields["last"] == "unknown")
        #expect(zeroFields["bytes"] == "0")

        let unsupported = TranscriptCorrectionDiagnostics()
        #expect(unsupported.markStarted(index: 0) == 1)
        let unsupportedFields = diagnosticsFields(unsupported.freeze().requestFields["request1"] ?? "")
        #expect(unsupportedFields["outcome"] == "pending")
        #expect(unsupportedFields["first"] == "unknown")
        #expect(unsupportedFields["last"] == "unknown")
        #expect(unsupportedFields["bytes"] == "unknown")
    }

}
