import Foundation

/// Owns the one correction pair allowed for a single preparation, including
/// replies that may finish while a labelled cut is still running.
actor TranscriptCorrectionAttempt {
    struct Metadata: Equatable, Sendable {
        let destination: String
        let provider: String?
        let modelID: String?
        let level: String?
    }

    struct Reply: Sendable {
        let replacements: [TranscriptCorrection.Replacement]?
        let failureReason: String?
    }

    struct Outcome: Sendable {
        enum End: Equatable, Sendable { case replies, deadline, cancelled, staleInput, settingsChanged }
        let end: End
        let metadata: Metadata?
        let first: [TranscriptCorrection.Replacement]?
        let second: [TranscriptCorrection.Replacement]?
        let requestStarts: Int
        let failureReasons: [String]
    }

    enum Start: Equatable, Sendable { case started, reused, staleInput, settingsChanged, cancelled }

    typealias CloudRequest = @Sendable (@escaping @Sendable () -> Int) async -> Reply
    typealias LocalRequest = @Sendable () async -> (first: [TranscriptCorrection.Replacement]?, second: [TranscriptCorrection.Replacement]?, failureReason: String?)

    private enum State {
        case idle
        case running
        case finished(Outcome)
    }

    private var state: State = .idle
    private var inputCueTexts: [String]?
    private var planMetadata: Metadata?
    private var replies: [Int: Reply] = [:]
    private var cloudTasks: [Task<Void, Never>] = []
    private var localTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var cutoff: ContinuousClock.Instant?
    private let requestStarts = TranscriptCorrectionRequestStartCounter()

    /// Starts both cloud sends once. Matching retries reuse this pair; changed
    /// cue text or settings close it and never start a second pair.
    func startCloud(
        cueTexts: [String], metadata: Metadata,
        first: @escaping CloudRequest,
        second: @escaping CloudRequest
    ) -> Start {
        let start = begin(cueTexts: cueTexts, metadata: metadata)
        guard start == .started else { return start }
        let senders = [first, second]
        cloudTasks = senders.enumerated().map { index, send in
            Task {
                guard !Task.isCancelled else { return }
                let reply = await send { [requestStarts] in requestStarts.record() }
                self.finish(reply, at: index)
            }
        }
        return .started
    }

    /// Starts one local worker that returns both independent pass results.
    func startLocal(cueTexts: [String], metadata: Metadata, run: @escaping LocalRequest) -> Start {
        let start = begin(cueTexts: cueTexts, metadata: metadata)
        guard start == .started else { return start }
        localTask = Task {
            guard !Task.isCancelled else { return }
            let result = await run()
            self.finishLocal(result)
        }
        return .started
    }

    /// Reports the wait and returns as soon as both replies arrive, the deadline
    /// expires, or the preparation is cancelled. Late replies are discarded.
    func wait(
        limit: Duration, heartbeat: Duration = .seconds(10),
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async -> Outcome {
        let start = ContinuousClock.now
        onStatus(PodcastPreparationProgress(
            stage: "transcript.correct.wait",
            detail: "Waiting up to \(limit.components.seconds) seconds for transcript correction"
        ))
        if case .finished(let outcome) = state { return outcome }
        guard case .running = state else {
            return Outcome(end: .staleInput, metadata: nil, first: nil, second: nil,
                           requestStarts: 0, failureReasons: [])
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                let deadline = start + limit
                cutoff = deadline
                // Local workers already report progress. A cloud sender may be silent until it exits.
                let interval = localTask == nil && heartbeat > .zero ? heartbeat : limit
                deadlineTask = Task {
                    while ContinuousClock.now < deadline {
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        do { try await Task.sleep(for: min(interval, max(.zero, remaining))) }
                        catch { return }
                        guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
                        let seconds = start.duration(to: .now).components.seconds
                        onStatus(PodcastPreparationProgress(
                            stage: "transcript.correct.wait",
                            detail: "Waiting for transcript correction. \(seconds) seconds elapsed."
                        ))
                    }
                    self.expire()
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    /// Cancels unfinished work without waiting for non-cooperative cloud senders.
    func cancel() {
        // Stop can reach the actor before the admitted work gets its first turn.
        if case .idle = state {
            state = .finished(Outcome(end: .cancelled, metadata: nil, first: nil, second: nil,
                                      requestStarts: 0, failureReasons: []))
            return
        }
        guard case .running = state else { return }
        cloudTasks.forEach { $0.cancel() }
        localTask?.cancel()
        finish(Outcome(end: .cancelled, metadata: planMetadata,
                       first: replies[0]?.replacements, second: replies[1]?.replacements,
                       requestStarts: requestStarts.value,
                       failureReasons: replies.values.compactMap(\.failureReason)))
    }

    /// Local worker cancellation must be reaped by the runner before the caller
    /// returns. Cloud senders are deliberately not awaited here.
    func awaitLocalCleanup() async {
        let task = localTask
        await task?.value
    }

    /// Returns the plan identity only for the exact cue text that was requested.
    func hasStarted() -> Bool { inputCueTexts != nil }

    func validateInput(cueTexts: [String]) -> Bool {
        guard let inputCueTexts else { return true }
        guard inputCueTexts == cueTexts else {
            invalidateForChangedInput()
            return false
        }
        return true
    }

    func currentMetadata() -> Metadata? {
        if case .finished(let outcome) = state { return outcome.metadata }
        return planMetadata
    }

    func metadata(for cueTexts: [String]) -> Metadata? {
        guard inputCueTexts == cueTexts else {
            if inputCueTexts != nil { invalidateForChangedInput() }
            return nil
        }
        if case .finished(let outcome) = state { return outcome.metadata }
        return planMetadata
    }

    private func begin(cueTexts: [String], metadata: Metadata) -> Start {
        // The children own their cancellation, so check the parent before spawning them.
        if Task.isCancelled {
            cancel()
            return .cancelled
        }
        if case .finished(let result) = state, result.end == .cancelled { return .cancelled }
        guard let inputCueTexts else {
            guard case .idle = state else { return .staleInput }
            self.inputCueTexts = cueTexts
            planMetadata = metadata
            state = .running
            return .started
        }
        guard inputCueTexts == cueTexts else {
            invalidateForChangedInput()
            return .staleInput
        }
        guard planMetadata == metadata else {
            invalidateForChangedSettings()
            return .settingsChanged
        }
        if case .finished = state { return .reused }
        if case .running = state { return .reused }
        return .staleInput
    }

    private func finish(_ reply: Reply, at index: Int) {
        guard case .running = state else { return }
        if let cutoff, ContinuousClock.now >= cutoff { expire(); return }
        replies[index] = reply
        guard replies[0] != nil, replies[1] != nil else { return }
        finish(Outcome(
            end: .replies, metadata: planMetadata,
            first: replies[0]?.replacements, second: replies[1]?.replacements,
            requestStarts: requestStarts.value,
            failureReasons: replies.values.compactMap(\.failureReason)
        ))
    }

    private func finishLocal(
        _ result: (first: [TranscriptCorrection.Replacement]?, second: [TranscriptCorrection.Replacement]?, failureReason: String?)
    ) {
        guard case .running = state else { return }
        if let cutoff, ContinuousClock.now >= cutoff { expire(); return }
        finish(Outcome(end: .replies, metadata: planMetadata, first: result.first, second: result.second,
                       requestStarts: 0, failureReasons: result.failureReason.map { [$0] } ?? []))
    }

    private func expire() {
        guard case .running = state else { return }
        cloudTasks.forEach { $0.cancel() }
        localTask?.cancel()
        finish(Outcome(end: .deadline, metadata: planMetadata,
                       first: replies[0]?.replacements, second: replies[1]?.replacements,
                       requestStarts: requestStarts.value,
                       failureReasons: replies.values.compactMap(\.failureReason)))
    }

    private func invalidateForChangedInput() {
        cloudTasks.forEach { $0.cancel() }
        localTask?.cancel()
        let outcome = Outcome(end: .staleInput, metadata: planMetadata, first: nil, second: nil,
                              requestStarts: requestStarts.value, failureReasons: [])
        if case .running = state { finish(outcome) }
        else { state = .finished(outcome) }
    }

    private func invalidateForChangedSettings() {
        cloudTasks.forEach { $0.cancel() }
        localTask?.cancel()
        let outcome = Outcome(end: .settingsChanged, metadata: planMetadata, first: nil, second: nil,
                              requestStarts: requestStarts.value, failureReasons: [])
        if case .running = state { finish(outcome) }
        else { state = .finished(outcome) }
    }

    private func finish(_ outcome: Outcome) {
        guard case .running = state else { return }
        state = .finished(outcome)
        deadlineTask?.cancel()
        deadlineTask = nil
        cutoff = nil
        continuation?.resume(returning: outcome)
        continuation = nil
    }
}

private final class TranscriptCorrectionRequestStartCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0

    @discardableResult
    func record() -> Int {
        lock.withLock {
            starts += 1
            return starts
        }
    }

    var value: Int { lock.withLock { starts } }
}
