import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

extension PodcastPreparationPipelineTests {
    private static let diagnosticsPolicy = PodcastPreparationPolicySnapshot(
        transcriptPolicy: .bestAvailable, removeAds: false)

    private func makeDiagnosticsPipeline(
        _ fixture: Fixture,
        defaults: UserDefaults,
        sender: any LabellerSending,
        worker: some PodcastPipelineRunning,
        cloudWait: Duration? = nil
    ) async -> PodcastPreparationPipeline {
        let adPreferences = AdLabellerPreferences(preferences: defaults)
        let services = PodcastLabellingServices(
            preferences: adPreferences,
            counter: LabellerRequestCounter(preferences: defaults),
            keyStore: InMemoryLabellerKeyStore(key: Self.labelledKey),
            sender: sender)
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: defaults)
        correctionPreferences.destination = .provider(.opencodeGoKey)
        correctionPreferences.isEnabled = true
        let pipeline = PodcastPreparationPipeline(
            store: fixture.store, workDirectory: fixture.workDirectory, runner: worker,
            now: { Date(timeIntervalSince1970: 1_700_000_200) }, appVersion: nil,
            labelling: services, transcriptCorrectionPreferences: correctionPreferences,
            transcriptCorrectionSenderFactory: { _ in sender })
        if let cloudWait { await pipeline.setTranscriptCorrectionCloudWaitForTesting(cloudWait) }
        return pipeline
    }

    private func makeDiagnosticsWorker(_ fixture: Fixture, audioURL: URL? = nil) -> WorkerStub {
        WorkerStub(response: [
            "ok": true, "timing": "aligned", "audioPath": (audioURL ?? fixture.audioURL).path,
            "audioChanged": false, "durationSeconds": 12, "text": "Fizzbolt makes widgets.",
            "cues": [["startSeconds": 0.0, "endSeconds": 3.0, "text": "Fizzbolt makes widgets."]],
            "removedSeconds": 0, "adSegments": [[String: Any]](), "keepIntervals": [[String: Any]](),
            "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()],
        ])
    }

    private func summaries(in entries: [PreparationJournalEntry]) -> [PreparationJournalEntry] {
        entries.filter {
            $0.status.step == "transcript.correct.skipped" || $0.status.step == "transcript.correct.complete"
        }
    }

    private func waitForStage(
        _ stage: String, in status: StatusLog, timeout: Duration = .seconds(5)
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !status.stages.contains(stage), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func journalRecordsBothCloudRequestSummariesInReversedCompletionOrder() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let sender = ControlledCorrectionSender()
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture))
        let task = Task {
            try await pipeline.prepare(episodeID: fixture.episodeID, policy: Self.diagnosticsPolicy)
        }
        #expect(await sender.waitForStarts(2))
        await sender.emitOutput(tag: 1, bytes: 17)
        await sender.emitOutcome(tag: 1, outcome: .exited(0))
        await sender.emitOutput(tag: 2, bytes: 29)
        await sender.emitOutcome(tag: 2, outcome: .exited(0))
        await sender.complete(tag: 2, text: Self.agreedFix)
        #expect(await sender.waitForReturns(1))
        await sender.complete(tag: 1, text: Self.agreedFix)
        #expect(await sender.waitForReturns(2))
        _ = try await task.value

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summaryRows = summaries(in: entries)
        #expect(summaryRows.count == 1)
        let complete = try #require(summaryRows.first)
        #expect(complete.status.step == "transcript.correct.complete")
        let fields = try #require(complete.status.evidence?.fields)
        #expect(fields["replies"] == "2")
        #expect(fields["refused"] == "0")
        #expect(fields["requestStarts"] == "2")
        #expect(fields["endReason"] == "replies")
        #expect(fields["correctionRevision"] == "transcript-correction-v1")
        #expect(fields["destination"] == "provider")
        let first = diagnosticsFields(try #require(fields["request1"]))
        let second = diagnosticsFields(try #require(fields["request2"]))
        #expect(Set(first.keys) == ["outcome", "elapsed", "first", "last", "bytes", "transport"])
        #expect(Set(second.keys) == Set(first.keys))
        #expect(first["outcome"] == "usable")
        #expect(second["outcome"] == "usable")
        #expect(first["bytes"] == "17")
        #expect(second["bytes"] == "29")
        #expect(first["transport"] == "exit-zero")
        #expect(second["transport"] == "exit-zero")
        for value in [first, second] {
            #expect(Int(value["elapsed"] ?? "") != nil)
            #expect(Int(value["first"] ?? "") != nil)
            #expect(Int(value["last"] ?? "") != nil)
        }
        let requestRows = entries.filter { $0.id.contains("|transcript.correct.request#") }
        #expect(requestRows.count == 2)
        for row in requestRows {
            let requestFields = try #require(row.status.evidence?.fields)
            #expect(requestFields["request1"] == nil)
            #expect(requestFields["request2"] == nil)
            #expect(requestFields["endReason"] == nil)
            #expect(requestFields["requestStarts"] != nil)
        }
        for entry in entries {
            guard let evidence = entry.status.evidence else { continue }
            #expect(evidence.fields.count <= 16)
            #expect(evidence.fields.allSatisfy { $0.key.count <= 64 && $0.value.count <= 256 })
            #expect(!String(describing: evidence.fields).contains("Fizzbolt"))
        }
        #expect(await sender.callCount == 2)
    }

    @Test func deadlineKeepsEarlyReplyAndFreezesBothSummariesAgainstLateOutput() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let sender = ControlledCorrectionSender()
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture), cloudWait: .seconds(2))
        let task = Task {
            try await pipeline.prepare(episodeID: fixture.episodeID, policy: Self.diagnosticsPolicy)
        }
        #expect(await sender.waitForStarts(2))
        await sender.emitOutput(tag: 1, bytes: 13)
        await sender.emitOutcome(tag: 1, outcome: .exited(0))
        await sender.emitOutput(tag: 2, bytes: 41)
        await sender.complete(tag: 1, text: Self.agreedFix)
        #expect(await sender.waitForReturns(1))
        _ = try await task.value

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summaryRows = summaries(in: entries)
        #expect(summaryRows.count == 1)
        let skipped = try #require(summaryRows.first)
        #expect(skipped.status.step == "transcript.correct.skipped")
        let fields = try #require(skipped.status.evidence?.fields)
        #expect(fields["replies"] == "1")
        #expect(fields["requestStarts"] == "2")
        #expect(fields["endReason"] == "deadline")
        let first = diagnosticsFields(try #require(fields["request1"]))
        let second = diagnosticsFields(try #require(fields["request2"]))
        #expect(first["outcome"] == "usable")
        #expect(first["bytes"] == "13")
        #expect(first["transport"] == "exit-zero")
        #expect(second["outcome"] == "pending")
        #expect(second["bytes"] == "41")
        #expect(second["transport"] == "unknown")
        #expect(Int(second["elapsed"] ?? "") != nil)
        #expect(Int(second["first"] ?? "") != nil)
        #expect(Int(second["last"] ?? "") != nil)

        await sender.emitOutput(tag: 2, bytes: 999)
        await sender.emitOutcome(tag: 2, outcome: .exited(0))
        await sender.complete(tag: 2, text: Self.agreedFix)
        #expect(await sender.waitForReturns(2))
        let later = try await fixture.store.preparationJournal(for: requestID)
        let laterSkipped = try #require(later.first { $0.id == skipped.id })
        #expect(laterSkipped.status.evidence?.fields == fields)
        #expect(summaries(in: later).count == 1)

        let reopened = try LocalLibraryStore(url: fixture.root.appendingPathComponent("library.sqlite"))
        let reopenedEntries = try await reopened.preparationJournal(for: requestID)
        let reopenedSkipped = try #require(reopenedEntries.first { $0.id == skipped.id })
        #expect(reopenedSkipped.status.evidence?.fields == fields)
    }

    @Test func progressOnlySenderRecordsMonotoneBytesAndDeadlineKeepsOriginalTranscript() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let sender = ProgressOnlyCorrectionSender(progressByTag: [[0, 33], [0]])
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture), cloudWait: .seconds(2))
        let task = Task {
            try await pipeline.prepare(episodeID: fixture.episodeID, policy: Self.diagnosticsPolicy)
        }
        #expect(await sender.waitForStarts(2))
        try await Task.sleep(for: .milliseconds(25))
        await sender.emitProgress(tag: 1, bytes: 33)
        await sender.emitProgress(tag: 1, bytes: 17)
        await sender.emitProgress(tag: 1, bytes: 0)
        await sender.complete(tag: 1, text: Self.agreedFix)
        #expect(await sender.waitForReturns(1))
        _ = try await task.value

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summary = try #require(summaries(in: entries).first)
        #expect(summary.status.step == "transcript.correct.skipped")
        let fields = try #require(summary.status.evidence?.fields)
        #expect(fields["replies"] == "1")
        #expect(fields["endReason"] == "deadline")
        let first = diagnosticsFields(try #require(fields["request1"]))
        let second = diagnosticsFields(try #require(fields["request2"]))
        #expect(first["outcome"] == "usable")
        #expect(first["bytes"] == "33")
        #expect(first["transport"] == "unknown")
        let firstOutput = try #require(Int(first["first"] ?? ""))
        let lastOutput = try #require(Int(first["last"] ?? ""))
        #expect(firstOutput == lastOutput)
        #expect(second["outcome"] == "pending")
        #expect(second["bytes"] == "0")
        #expect(second["first"] == "unknown")
        #expect(second["last"] == "unknown")

        let ready = try #require(try await fixture.store.readyRevision(for: fixture.episodeID))
        let transcript = try #require(try await fixture.store.transcript(
            for: fixture.episodeID, revisionID: ready.revision.revisionID))
        #expect(transcript.text == "Fizzbolt makes widgets.")
        #expect(transcript.cues?.map(\.text) == ["Fizzbolt makes widgets."])
        #expect(transcript.cues?.map(\.startSeconds) == [0])
        #expect(transcript.cues?.map(\.endSeconds) == [3])

        await sender.emitProgress(tag: 1, bytes: 999)
        await sender.emitProgress(tag: 2, bytes: 999)
        await sender.complete(tag: 2, text: Self.agreedFix)
        #expect(await sender.waitForReturns(2))
        let later = try await fixture.store.preparationJournal(for: requestID)
        let laterSummary = try #require(later.first { $0.id == summary.id })
        #expect(laterSummary.status.evidence?.fields == fields)
    }

    @Test func stopDuringCloudWaitReportsOneSkippedSummaryBeforeTerminalCancellationInPrepare() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let sender = ControlledCorrectionSender()
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture))
        let status = StatusLog()
        let task = Task {
            try await pipeline.prepare(
                episodeID: fixture.episodeID, policy: Self.diagnosticsPolicy,
                onStatus: { status.append($0.stage) })
        }
        #expect(await sender.waitForStarts(2))
        await waitForStage("transcript.correct.wait", in: status)
        #expect(status.stages.contains("transcript.correct.wait"))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancelled preparation unexpectedly succeeded")
        } catch is CancellationError {
        } catch {
            Issue.record("cancelled preparation failed with an unexpected error: \(error)")
        }
        await sender.complete(tag: 1, text: Self.agreedFix)
        await sender.complete(tag: 2, text: Self.agreedFix)
        #expect(await sender.waitForReturns(2))

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summaryRows = summaries(in: entries)
        #expect(summaryRows.count == 1)
        let skipped = try #require(summaryRows.first)
        #expect(skipped.status.step == "transcript.correct.skipped")
        let fields = try #require(skipped.status.evidence?.fields)
        #expect(fields["replies"] == "0")
        #expect(fields["requestStarts"] == "2")
        #expect(fields["endReason"] == "cancelled")
        #expect(diagnosticsFields(try #require(fields["request1"]))["outcome"] == "pending")
        #expect(diagnosticsFields(try #require(fields["request2"]))["outcome"] == "pending")
        let terminal = try #require(entries.first { $0.status.terminal })
        #expect(terminal.status.terminalResult?.outcome == .cancelled)
        let skippedIndex = try #require(entries.firstIndex { $0.id == skipped.id })
        let terminalIndex = try #require(entries.firstIndex { $0.id == terminal.id })
        #expect(skippedIndex < terminalIndex)
        #expect(await sender.callCount == 2)
        let reopened = try LocalLibraryStore(url: fixture.root.appendingPathComponent("library.sqlite"))
        let reopenedEntries = try await reopened.preparationJournal(for: requestID)
        let reopenedSkipped = try #require(reopenedEntries.first { $0.id == skipped.id })
        #expect(reopenedSkipped.status.evidence?.fields == fields)
        let reopenedTerminalIndex = try #require(reopenedEntries.firstIndex { $0.status.terminal })
        let reopenedSkippedIndex = try #require(reopenedEntries.firstIndex { $0.id == skipped.id })
        #expect(reopenedSkippedIndex < reopenedTerminalIndex)
    }

    @Test func stopDuringCloudWaitReportsOneSkippedSummaryBeforeTerminalCancellationInPrepareAgain() async throws {
        let fixture = try await Fixture(labelled: true)
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        _ = try await fixture.pipeline(Fixture.cuttingStub(), engineVersion: Self.olderEngine)
            .prepare(episodeID: fixture.episodeID)
        let candidate = try #require(try await fixture.store.podcastEpisodesToPrepareAgain().first)
        let staged = try fixture.staged(Fixture.originalBody)
        let sender = ControlledCorrectionSender()
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture, audioURL: staged.url))
        let status = StatusLog()
        let task = Task {
            try await pipeline.prepareAgain(
                candidate: candidate, stage: { staged }, policy: Self.diagnosticsPolicy,
                onStatus: { status.append($0.stage) })
        }
        #expect(await sender.waitForStarts(2))
        await waitForStage("transcript.correct.wait", in: status)
        #expect(status.stages.contains("transcript.correct.wait"))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("cancelled prepare-again unexpectedly succeeded")
        } catch is CancellationError {
        } catch {
            Issue.record("cancelled prepare-again failed with an unexpected error: \(error)")
        }
        await sender.complete(tag: 1, text: Self.agreedFix)
        await sender.complete(tag: 2, text: Self.agreedFix)
        #expect(await sender.waitForReturns(2))

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summaryRows = summaries(in: entries)
        #expect(summaryRows.count == 1)
        let skipped = try #require(summaryRows.first)
        #expect(skipped.status.step == "transcript.correct.skipped")
        let fields = try #require(skipped.status.evidence?.fields)
        #expect(fields["replies"] == "0")
        #expect(fields["requestStarts"] == "2")
        #expect(fields["endReason"] == "cancelled")
        let terminal = try #require(entries.first { $0.status.terminal })
        #expect(terminal.status.terminalResult?.outcome == .cancelled)
        let skippedIndex = try #require(entries.firstIndex { $0.id == skipped.id })
        let terminalIndex = try #require(entries.firstIndex { $0.id == terminal.id })
        #expect(skippedIndex < terminalIndex)
        #expect(await sender.callCount == 2)
        let reopened = try LocalLibraryStore(url: fixture.root.appendingPathComponent("library.sqlite"))
        let reopenedEntries = try await reopened.preparationJournal(for: requestID)
        let reopenedSkipped = try #require(reopenedEntries.first { $0.id == skipped.id })
        #expect(reopenedSkipped.status.evidence?.fields == fields)
        let reopenedTerminalIndex = try #require(reopenedEntries.firstIndex { $0.status.terminal })
        let reopenedSkippedIndex = try #require(reopenedEntries.firstIndex { $0.id == skipped.id })
        #expect(reopenedSkippedIndex < reopenedTerminalIndex)
    }

    @Test func unusableCorrectionReplyIsInvalidInJournal() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let sender = ControlledCorrectionSender()
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture))
        let task = Task {
            try await pipeline.prepare(episodeID: fixture.episodeID, policy: Self.diagnosticsPolicy)
        }
        #expect(await sender.waitForStarts(2))
        await sender.complete(tag: 1, text: Self.agreedFix)
        await sender.complete(tag: 2, text: "not json")
        #expect(await sender.waitForReturns(2))
        _ = try await task.value

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summary = try #require(summaries(in: entries).first)
        #expect(summary.status.step == "transcript.correct.skipped")
        let fields = try #require(summary.status.evidence?.fields)
        #expect(fields["replies"] == "1")
        #expect(fields["requestStarts"] == "2")
        #expect(fields["endReason"] == "replies")
        #expect(diagnosticsFields(try #require(fields["request1"]))["outcome"] == "usable")
        #expect(diagnosticsFields(try #require(fields["request2"]))["outcome"] == "invalid")
        #expect(await sender.callCount == 2)
    }

    @Test func typedCorrectionFailuresStayDistinctWithoutDisclosingContent() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let sender = ControlledCorrectionSender()
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture))
        let task = Task {
            try await pipeline.prepare(episodeID: fixture.episodeID, policy: Self.diagnosticsPolicy)
        }
        #expect(await sender.waitForStarts(2))
        await sender.fail(tag: 1, failure: .keyRejected)
        await sender.fail(tag: 2, failure: .usageLimit)
        _ = try await task.value

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summary = try #require(summaries(in: entries).first)
        let fields = try #require(summary.status.evidence?.fields)
        #expect(fields["replies"] == "0")
        #expect(fields["requestStarts"] == "2")
        #expect(fields["endReason"] == "replies")
        #expect(diagnosticsFields(try #require(fields["request1"]))["outcome"] == "key-rejected")
        #expect(diagnosticsFields(try #require(fields["request2"]))["outcome"] == "usage-limit")
        #expect(await sender.callCount == 2)
        for entry in entries {
            #expect(!entry.status.detail.contains("Fizzbolt"))
            if let evidence = entry.status.evidence {
                #expect(!String(describing: evidence.fields).contains("Fizzbolt"))
            }
        }
    }

    @Test func untypedCorrectionFailureIsUnknownDistinctFromTemporaryAndPending() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let sender = ControlledCorrectionSender()
        let pipeline = await makeDiagnosticsPipeline(
            fixture, defaults: defaults, sender: sender,
            worker: makeDiagnosticsWorker(fixture))
        let task = Task {
            try await pipeline.prepare(episodeID: fixture.episodeID, policy: Self.diagnosticsPolicy)
        }
        #expect(await sender.waitForStarts(2))
        let rawErrorMarker = "RAW_UNTYPED_CORRECTION_ERROR_MUST_NOT_PERSIST"
        await sender.fail(
            tag: 1,
            error: NSError(domain: rawErrorMarker, code: 731,
                           userInfo: [NSLocalizedDescriptionKey: rawErrorMarker]))
        await sender.fail(tag: 2, failure: .temporary)
        _ = try await task.value

        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        let summary = try #require(summaries(in: entries).first)
        #expect(summary.status.step == "transcript.correct.skipped")
        let fields = try #require(summary.status.evidence?.fields)
        #expect(fields["requestStarts"] == "2")
        #expect(fields["replies"] == "0")
        #expect(fields["endReason"] == "replies")
        let untyped = diagnosticsFields(try #require(fields["request1"]))
        let typedTemporary = diagnosticsFields(try #require(fields["request2"]))
        #expect(untyped["outcome"] == "unknown")
        #expect(typedTemporary["outcome"] == "temporary")
        #expect(untyped["outcome"] != "pending")
        #expect(typedTemporary["outcome"] != "pending")
        #expect(untyped["outcome"] != typedTemporary["outcome"])
        #expect(await sender.callCount == 2)
        for entry in entries {
            #expect(!entry.status.detail.contains(rawErrorMarker))
            if let evidence = entry.status.evidence {
                #expect(!String(describing: evidence.fields).contains(rawErrorMarker))
            }
        }
    }

    @Test func deferredPreparationSendsNoCorrectionRequestOrEvidence() async throws {
        let fixture = try await Fixture()
        let (defaults, defaultsName) = makeDefaults()
        defer { fixture.remove(); defaults.removePersistentDomain(forName: defaultsName) }
        let clock = RetryTestClock()
        let sender = DeferralSender()
        try await saveFeed(in: fixture.store)
        let adPreferences = AdLabellerPreferences(preferences: defaults)
        adPreferences.isEnabled = true
        adPreferences.setConfirmed(feedID: Self.labelledFeedID.rawValue, true)
        let services = PodcastLabellingServices(
            preferences: adPreferences,
            counter: LabellerRequestCounter(preferences: defaults),
            keyStore: InMemoryLabellerKeyStore(key: Self.labelledKey),
            sender: sender)
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: defaults)
        correctionPreferences.destination = .provider(.opencodeGoKey)
        correctionPreferences.isEnabled = true
        let worker = retryWorker(try writeCueFile(to: fixture.workDirectory), fixture: fixture)
        let pipeline = PodcastPreparationPipeline(
            store: fixture.store, workDirectory: fixture.workDirectory, runner: worker,
            now: { clock.now }, appVersion: nil, labelling: services,
            transcriptCorrectionPreferences: correctionPreferences,
            transcriptCorrectionSenderFactory: { _ in sender })
        let attempt = try await startTicket(fixture, clock: clock)
        let error = try await prepareExpectingWait(pipeline, fixture, attempt: attempt)
        #expect(error?.isLabellerWaiting == true)
        #expect(sender.adCount == 1)
        #expect(sender.correctionCount == 0)
        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let entries = try await fixture.store.preparationJournal(for: requestID)
        #expect(!entries.contains { $0.status.step?.hasPrefix("transcript.correct") == true })
        #expect(!entries.contains { $0.status.evidence?.kind == "transcript-correction" })
        #expect(!String(describing: entries).contains("Fizzbolt"))
    }
}
