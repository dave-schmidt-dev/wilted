import Foundation
import os
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Transcript correction attempt")
struct TranscriptCorrectionAttemptTests {
    private actor PendingReplies {
        private var continuations: [CheckedContinuation<TranscriptCorrectionAttempt.Reply, Never>] = []
        private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
        private var returnWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
        private var starts = 0
        private var returns = 0

        func send(onStarted: @escaping @Sendable () -> Int) async -> TranscriptCorrectionAttempt.Reply {
            _ = onStarted()
            let reply = await withCheckedContinuation { continuation in
                starts += 1
                continuations.append(continuation)
                let ready = startWaiters.filter { $0.0 <= starts }
                startWaiters.removeAll { $0.0 <= starts }
                ready.forEach { $0.1.resume() }
            }
            returns += 1
            let ready = returnWaiters.filter { $0.0 <= returns }
            returnWaiters.removeAll { $0.0 <= returns }
            ready.forEach { $0.1.resume() }
            return reply
        }

        func waitForStarts(_ count: Int) async {
            guard starts < count else { return }
            await withCheckedContinuation { startWaiters.append((count, $0)) }
        }

        func waitForReturns(_ count: Int) async {
            guard returns < count else { return }
            await withCheckedContinuation { returnWaiters.append((count, $0)) }
        }

        func releaseAll(_ reply: TranscriptCorrectionAttempt.Reply) {
            let waiting = continuations
            continuations.removeAll()
            waiting.forEach { $0.resume(returning: reply) }
        }
    }

    private actor StartGate {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            opened = true
            let pending = waiters
            waiters = []
            pending.forEach { $0.resume() }
        }
    }

    private actor ContextRecorder {
        private var contexts: [TranscriptCorrectionRequestContext] = []
        private var returned = 0

        func record(_ context: TranscriptCorrectionRequestContext) { contexts.append(context) }
        func count() -> Int { contexts.count }
        func returnedCount() -> Int { returned }
        func markReturned() { returned += 1 }

        func emitOutput(_ bytes: Int) {
            for context in contexts { context.observer.onOutputBytes(bytes) }
        }

        func emitOutcome(_ outcome: OpenCodeChildOutcome) {
            for context in contexts { context.observer.onProcessOutcome(outcome) }
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private let metadata = TranscriptCorrectionAttempt.Metadata(
        destination: "provider", provider: "opencodeGoKey", modelID: "m", level: "low")

    @Test func matchingRetryReusesOnlyOnePair() async {
        let attempt = TranscriptCorrectionAttempt()
        let sends = Counter()
        let send: TranscriptCorrectionAttempt.CloudRequest = { started in
            _ = started()
            sends.increment()
            return .init(replacements: [], failureReason: nil)
        }
        #expect(await attempt.startCloud(cueTexts: ["same source"], metadata: metadata,
                                         first: send, second: send) == .started)
        #expect(await attempt.startCloud(cueTexts: ["same source"], metadata: metadata,
                                         first: send, second: send) == .reused)
        let outcome = await attempt.wait(limit: .seconds(1)) { _ in }
        #expect(outcome.end == .replies)
        #expect(outcome.requestStarts == 2)
        #expect(sends.count == 2)
    }

    @Test func changedRetryInputCancelsTheOldPairAndRejectsLateReplies() async {
        let attempt = TranscriptCorrectionAttempt()
        let pending = PendingReplies()
        let oldReply = TranscriptCorrectionAttempt.Reply(
            replacements: [.init(from: "OldName", to: "NewName", rule: "c", why: "fixture")],
            failureReason: nil)
        let send: TranscriptCorrectionAttempt.CloudRequest = { await pending.send(onStarted: $0) }
        #expect(await attempt.startCloud(cueTexts: ["old source"], metadata: metadata,
                                         first: send, second: send) == .started)
        await pending.waitForStarts(2)
        #expect(await attempt.validateInput(cueTexts: ["changed source"]) == false)
        let outcome = await attempt.wait(limit: .milliseconds(10)) { _ in }
        #expect(outcome.end == .staleInput)
        #expect(outcome.requestStarts == 2)
        await pending.releaseAll(oldReply)
        await pending.waitForReturns(2)
        let late = await attempt.wait(limit: .milliseconds(10)) { _ in }
        #expect(late.end == .staleInput)
        #expect(late.first == nil && late.second == nil)
    }

    @Test func changedProviderSettingsDoNotStartASecondPair() async {
        let attempt = TranscriptCorrectionAttempt()
        let pending = PendingReplies()
        let sends = Counter()
        let send: TranscriptCorrectionAttempt.CloudRequest = { started in
            sends.increment()
            return await pending.send(onStarted: started)
        }
        #expect(await attempt.startCloud(cueTexts: ["same source"], metadata: metadata,
                                         first: send, second: send) == .started)
        await pending.waitForStarts(2)
        #expect(sends.count == 2)
        let changed = TranscriptCorrectionAttempt.Metadata(
            destination: "provider", provider: "anthropicKey", modelID: "m2", level: "low")
        #expect(await attempt.startCloud(cueTexts: ["same source"], metadata: changed,
                                         first: send, second: send) == .settingsChanged)
        let outcome = await attempt.wait(limit: .seconds(1)) { _ in }
        #expect(outcome.end == .settingsChanged)
        #expect(outcome.requestStarts == 2)
        await pending.releaseAll(.init(replacements: [], failureReason: nil))
        await pending.waitForReturns(2)
        #expect(sends.count == 2)
    }

    @Test func cancellationBeforeCloudOrLocalStartPreventsAnyWork() async {
        let cloudWork = Counter()
        let localWork = Counter()
        let cloud: TranscriptCorrectionAttempt.CloudRequest = { markStarted in
            cloudWork.increment()
            _ = markStarted()
            return .init(replacements: [], failureReason: nil)
        }
        let local: TranscriptCorrectionAttempt.LocalRequest = {
            localWork.increment()
            return ([], [], nil)
        }

        let cancelledParentCloud = TranscriptCorrectionAttempt()
        let cloudTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cancelledParentCloud.startCloud(
                cueTexts: ["source"], metadata: metadata, first: cloud, second: cloud
            )
        }
        #expect(await cloudTask.value == .cancelled)

        let cancelledParentLocal = TranscriptCorrectionAttempt()
        let localTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cancelledParentLocal.startLocal(
                cueTexts: ["source"], metadata: metadata, run: local
            )
        }
        #expect(await localTask.value == .cancelled)

        let stoppedCloud = TranscriptCorrectionAttempt()
        await stoppedCloud.cancel()
        #expect(await stoppedCloud.startCloud(
            cueTexts: ["source"], metadata: metadata, first: cloud, second: cloud
        ) == .cancelled)

        let stoppedLocal = TranscriptCorrectionAttempt()
        await stoppedLocal.cancel()
        #expect(await stoppedLocal.startLocal(
            cueTexts: ["source"], metadata: metadata, run: local
        ) == .cancelled)

        #expect(cloudWork.count == 0)
        #expect(localWork.count == 0)
    }

    @Test func reversedStartsBindOrdinalToTheirSenderIndex() async {
        let attempt = TranscriptCorrectionAttempt()
        let gate = StartGate()
        let ordinals = OSAllocatedUnfairLock<[Int: Int]>(initialState: [:])
        let started = await attempt.startCloud(
            cueTexts: ["source"], metadata: metadata,
            first: { markStarted in
                await gate.wait()
                let ordinal = markStarted()
                ordinals.withLock { $0[0] = ordinal }
                return .init(replacements: [], failureReason: "invalid", requestOutcome: .invalid)
            },
            second: { markStarted in
                let ordinal = markStarted()
                ordinals.withLock { $0[1] = ordinal }
                return .init(replacements: [], failureReason: nil, requestOutcome: .usable)
            })
        #expect(started == .started)
        let deadline = ContinuousClock.now + .seconds(5)
        while ordinals.withLock({ $0[1] == nil }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(ordinals.withLock { $0[1] } == 1)
        await gate.open()
        let outcome = await attempt.wait(limit: .seconds(1)) { _ in }
        #expect(outcome.end == .replies)
        #expect(ordinals.withLock { $0[0] } == 2)
        #expect(outcome.requestStarts == 2)
        #expect(outcome.diagnostics.requests.map(\.ordinal) == [1, 2])
        #expect(outcome.diagnostics.requestFields["request1"]?.contains("outcome=usable") == true)
        #expect(outcome.diagnostics.requestFields["request2"]?.contains("outcome=invalid") == true)
    }

    @Test func noPhantomRowsWhenSendersFailBeforeStarting() async {
        let attempt = TranscriptCorrectionAttempt()
        let reply = TranscriptCorrectionAttempt.Reply(
            replacements: nil, failureReason: "admission failed", requestOutcome: .temporary)
        let started = await attempt.startObservedCloud(
            cueTexts: ["source"], metadata: metadata,
            first: { _ in reply }, second: { _ in reply })
        #expect(started == .started)
        let outcome = await attempt.wait(limit: .seconds(1)) { _ in }
        #expect(outcome.end == .replies)
        #expect(outcome.requestStarts == 0)
        #expect(outcome.diagnostics.requests.isEmpty)
        #expect(outcome.diagnostics.requestFields.isEmpty)
    }

    @Test func cancellationFreezesBeforeLateActivityAndLateReplies() async {
        let attempt = TranscriptCorrectionAttempt()
        let gate = StartGate()
        let recorder = ContextRecorder()
        let started = await attempt.startObservedCloud(
            cueTexts: ["source"], metadata: metadata,
            first: { context in
                _ = context.markStarted()
                context.observer.onOutputBytes(12)
                await recorder.record(context)
                await gate.wait()
                await recorder.markReturned()
                return .init(replacements: [], failureReason: "late", requestOutcome: .temporary)
            },
            second: { context in
                _ = context.markStarted()
                context.observer.onOutputBytes(24)
                await recorder.record(context)
                await gate.wait()
                await recorder.markReturned()
                return .init(replacements: [], failureReason: "late", requestOutcome: .temporary)
            })
        #expect(started == .started)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await recorder.count() >= 2 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await recorder.count() == 2)
        await attempt.cancel()
        let frozen = await attempt.finishedOutcome()
        #expect(frozen?.end == .cancelled)
        #expect(frozen?.requestStarts == 2)
        let before = frozen?.diagnostics
        #expect(before?.requests.compactMap(\.byteCount).sorted() == [12, 24])
        await recorder.emitOutput(999)
        await recorder.emitOutcome(.exited(0))
        await gate.open()
        let returnDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < returnDeadline {
            if await recorder.returnedCount() >= 2 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await recorder.returnedCount() == 2)
        let after = await attempt.finishedOutcome()?.diagnostics
        #expect(after == before)
        #expect(after?.requestFields == before?.requestFields)
        #expect(after?.requestFields["request1"]?.contains("outcome=pending") == true)
        #expect(after?.requestFields["request1"]?.contains("transport=unknown") == true)
    }

    @Test func correctionWaitIsRegisteredAsAStableJournalHeartbeat() async {
        #expect(JournalWrites.heartbeatStages.contains("transcript.correct.wait"))
        let writes = JournalWrites()
        let identifiers = OSAllocatedUnfairLock<[String]>(initialState: [])
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        for offset in [0.0, 1.0] {
            writes.enqueue(stage: "transcript.correct.wait", at: now.addingTimeInterval(offset)) { id in
                identifiers.withLock { $0.append(id) }
            }
        }
        await writes.drain()
        #expect(identifiers.withLock { $0 } == [
            "transcript.correct.wait#heartbeat", "transcript.correct.wait#heartbeat",
        ])
    }
}


/// Holds both correction replies beyond cancellation so the pipeline's attempt
/// owner must discard them after the cut stops.
private actor HeldCorrectionSender: LabellerSending {
    private static let adReply = #"{"breaks":[{"startSegment":1,"endSegment":2,"kind":"sponsor","label":"must-cut","advertisers":["Fizzbolt"]}]}"#
    private static let correctionReply = #"{"replace":[{"from":"Fizzbolt","to":"Fizbolt","rule":"c","why":"synthetic fixture"}]}"#

    private var starts = 0
    private var returns = 0
    private var released = false
    private var pending: [CheckedContinuation<LabellerResponse, Never>] = []

    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        onRequestStarted()
        guard request.prompt.hasPrefix(TranscriptCorrection.instruction) else {
            return LabellerResponse(text: Self.adReply, usage: LabellerUsage())
        }
        starts += 1
        if released {
            returns += 1
            return LabellerResponse(text: Self.correctionReply, usage: LabellerUsage())
        }
        let response = await withCheckedContinuation { pending.append($0) }
        returns += 1
        return response
    }

    func waitForStarts(_ count: Int, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while starts < count && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return starts >= count }
        }
        return starts >= count
    }

    func startCount() -> Int { starts }

    func releaseCorrections() {
        released = true
        let waiting = pending
        pending.removeAll()
        waiting.forEach { $0.resume(returning: LabellerResponse(text: Self.correctionReply, usage: LabellerUsage())) }
    }

    func waitForReturns(_ count: Int, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while returns < count && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return returns >= count }
        }
        return returns >= count
    }
}

/// Exposes the exact interval between label acceptance and a cut result.
private actor HeldCorrectionCutRunner: PodcastPipelineRunning {
    private let cuePath: String
    private let cueDigest: String
    private var cutEntered = false
    private var cancelled = false
    private var cutContinuation: CheckedContinuation<Void, Error>?

    init(cuePath: String, cueDigest: String) {
        self.cuePath = cuePath
        self.cueDigest = cueDigest
    }

    func codeRevision() async -> String? { nil }

    func waitForCut(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !cutEntered && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return cutEntered }
        }
        return cutEntered
    }

    func run(
        request data: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        let request = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let version = request["protocolVersion"] as? Int ?? 2
        if request["adStage"] as? String == "transcript" {
            return try JSONSerialization.data(withJSONObject: [
                "ok": true, "protocolVersion": version, "adStage": "transcript", "timing": "aligned",
                "durationSeconds": 12, "labellerCuesPath": cuePath, "labellerCuesDigest": cueDigest,
            ] as [String: Any])
        }
        guard request["adStage"] as? String == "cut",
              let outputPath = request["outputPath"] as? String else {
            throw PodcastPreparationError.workerUnavailable("unexpected correction cancellation fixture stage")
        }
        cutEntered = true
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    cutContinuation = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelPendingCut() }
        }
        try Task.checkCancellation()
        try PodcastPreparationPipelineTests.Fixture.cuttingAudio.write(to: URL(fileURLWithPath: outputPath))
        var answer = PodcastPreparationPipelineTests.cutResponse(audioPath: outputPath)
        answer["protocolVersion"] = version
        answer["text"] = "Fizzbolt makes synthetic widgets."
        answer["cues"] = [["startSeconds": 0.0, "endSeconds": 3.0, "text": "Fizzbolt makes synthetic widgets."]]
        return try JSONSerialization.data(withJSONObject: answer)
    }

    private func cancelPendingCut() {
        cancelled = true
        let continuation = cutContinuation
        cutContinuation = nil
        continuation?.resume(throwing: CancellationError())
    }
}

extension PodcastPreparationPipelineTests {
    @Test func cancellationDuringCutDiscardsBothLateCorrectionRepliesBeforePublication() async throws {
        let fixture = try await Fixture(labelled: true)
        defer { fixture.remove() }
        let adServices = try #require(fixture.labelling)
        let preferences = TranscriptCorrectionPreferences(preferences: adServices.preferences.preferences)
        preferences.destination = .provider(.opencodeGoKey)
        preferences.setModelID("deepseek-v4.1-flash", for: .opencodeGoKey)
        preferences.setLevel("low", for: .opencodeGoKey)
        preferences.isEnabled = true
        #expect(preferences.isEnabled)

        let sender = HeldCorrectionSender()
        let cue = try writeCueFile(to: fixture.workDirectory)
        let runner = HeldCorrectionCutRunner(cuePath: cue.path, cueDigest: cue.digest)
        let services = PodcastLabellingServices(
            preferences: adServices.preferences, counter: adServices.counter,
            keyStore: adServices.keyStore, sender: sender)
        let pipeline = PodcastPreparationPipeline(
            store: fixture.store, workDirectory: fixture.workDirectory, runner: runner,
            now: { Date(timeIntervalSince1970: 1_700_000_200) }, appVersion: nil,
            labelling: services, transcriptCorrectionPreferences: preferences,
            transcriptCorrectionSenderFactory: { _ in sender })
        let status = StatusLog()
        let task = Task {
            try await pipeline.prepare(
                episodeID: fixture.episodeID,
                onStatus: { status.append($0.stage, detail: $0.detail) })
        }

        let cutWasHeld = await runner.waitForCut(timeout: .seconds(5))
        let bothRequestsStarted = await sender.waitForStarts(2, timeout: .seconds(5))
        #expect(cutWasHeld)
        #expect(bothRequestsStarted)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancelled preparation unexpectedly published a revision")
        } catch is CancellationError {
            // Expected: the cut and its overlapping correction pair belong to this job.
        } catch {
            Issue.record("cancelled preparation failed with an unexpected error: \(error)")
        }

        let starts = await sender.startCount()
        await sender.releaseCorrections()
        #expect(await sender.waitForReturns(starts, timeout: .seconds(5)))
        let ready = try #require(try await fixture.store.readyRevision(for: fixture.episodeID))
        #expect(ready.revision.revisionID == fixture.revisionID)
        #expect(status.stages.filter { $0 == "transcript.correct.request" }.count == 2)
        #expect(!status.stages.contains("transcript.correct.complete"))
    }
}
