import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedBackgroundPreparationTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let store: LocalLibraryStore
        let model: WiltedMacModel
        let preferences: UserDefaults
        let episodeID: ItemID
        let feedID: ItemID
        let sequence: Int
        let processing: WiltedAutomationProcessingPolicy
        let policy: PodcastPreparationPolicySnapshot
        let runner: WiltedBackgroundNoOpPreparationRunner
        let labeller: WiltedBackgroundFakeLabeller?
        let labellingServices: PodcastLabellingServices?
        let now: Date
    }

    func testRequestStartsKeepTheTranscriptCorrectionProgressLabel() {
        for stage in ["transcript.correct.wait", "transcript.correct.request"] {
            let progress = PodcastPreparationProgress(stage: stage, detail: "")
            XCTAssertEqual(WiltedMacModel.preparationLabel(for: progress), "Checking names and spellings…")
        }
    }

    func testHandoffStageNamesUseTheWorkerStageInsteadOfSubstrings() {
        XCTAssertEqual(WiltedMacModel.backgroundProgressKey("ads.cut.render.progress"), "Rendering")
        XCTAssertEqual(WiltedMacModel.backgroundProgressKey("ads.label.start"), "Finding ads")
        XCTAssertEqual(WiltedMacModel.backgroundProgressKey("audio.publish"), "Verifying")
        XCTAssertEqual(WiltedMacModel.backgroundProgressKey("transcript.published.fetch"), "Transcribing")
        XCTAssertEqual(WiltedMacModel.backgroundProgressKey("worker.ready"), "Preparing")
    }

    func testSavedOffPeakEpisodeRunsOnceAndRemainsCompleteAfterRestart() async throws {
        try await checkSavedOffPeakEpisode(transcriptCorrection: false)
    }

    func testSavedOffPeakEpisodeRunsEnabledTranscriptCorrectionOnceAndRemainsCompleteAfterRestart() async throws {
        try await checkSavedOffPeakEpisode(transcriptCorrection: true)
    }

    private func checkSavedOffPeakEpisode(transcriptCorrection: Bool) async throws {
        let fixture = try await makeFixture(
            labellerOutcome: .empty, transcriptCorrection: transcriptCorrection
        )
        addTeardownBlock { [model = fixture.model] in await model.close() }
        let services = try XCTUnwrap(fixture.labellingServices)
        let labellingDefaults = services.preferences.preferences
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: labellingDefaults)
        XCTAssertEqual(correctionPreferences.destination, transcriptCorrection ? .provider(.opencodeGoKey) : .unavailable)
        XCTAssertEqual(correctionPreferences.isEnabled, transcriptCorrection)
        let session = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })

        guard case let .offPeak(window) = fixture.processing else { return XCTFail("Expected Off-peak") }
        let decision = try await fixture.model.savedOffPeakPreparationCandidates(
            in: fixture.store, opening: fixture.now, window: window,
            session: session, now: fixture.now, members: nil
        )
        let decidedIDs = decision.map { $0.ticket.subjectID }
        let decisionReasons = try session.history.load().map {
            "\($0.outcome.rawValue)/\($0.reason?.rawValue ?? "none")"
        }
        XCTAssertEqual(
            decidedIDs, [fixture.episodeID.rawValue],
            "Saved Off-peak admission should be eligible; history reasons: \(decisionReasons)"
        )

        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })

        let savedTicket = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        let ticket = try XCTUnwrap(savedTicket)
        XCTAssertEqual(ticket.state, .succeeded, "eligible saved attempt should finish; current ticket: \(ticket)")
        XCTAssertEqual(ticket.attemptCount, 1, "one admitted attempt should be charged exactly once")
        let firstInvocationCount = await fixture.runner.invocations
        XCTAssertEqual(firstInvocationCount, 2)
        let workerStages = await fixture.runner.stageCounts
        XCTAssertEqual(workerStages["transcript"], 1)
        XCTAssertEqual(workerStages["cut"], 1)
        let expectedSends = transcriptCorrection ? 3 : 1
        let expectedCorrections = transcriptCorrection ? 2 : 0
        let labelRequestCount = await fixture.labeller?.requestCount
        XCTAssertEqual(labelRequestCount, expectedSends, "the episode sends the exact expected provider requests")
        let adRequestCount = services.counter.count
        XCTAssertEqual(adRequestCount, 1, "the episode records exactly one ad call")
        XCTAssertEqual((labelRequestCount ?? 0) - adRequestCount, expectedCorrections)
        let storedReady = try await fixture.store.readyRevision(for: fixture.episodeID)
        let ready = try XCTUnwrap(storedReady)
        let storedTranscripts = try await fixture.store.transcripts(
            for: [fixture.episodeID: ready.revisionID]
        )
        XCTAssertEqual(
            storedTranscripts[fixture.episodeID]?.text,
            transcriptCorrection ? "Publisht fixture transcript." : "Published fixture transcript."
        )
        let journal = try await fixture.store.preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        )
        let correctionEntry = journal.first { $0.status.step == "transcript.correct.complete" }
        if transcriptCorrection {
            XCTAssertEqual(correctionEntry?.status.evidence?.fields["replies"], "2")
            XCTAssertEqual(correctionEntry?.status.evidence?.fields["applied"], "1")
        } else {
            XCTAssertNil(correctionEntry)
        }
        let events = try session.history.load()
        XCTAssertEqual(events.count, 1)
        let eventReasons = events.map { "\($0.outcome.rawValue)/\($0.reason?.rawValue ?? "none")" }
        XCTAssertEqual(events.first?.outcome, .completed, "terminal history outcome/reason: \(eventReasons)")
        XCTAssertTrue(events.first?.afterQuit == true)

        let restartedLabellingFactory: @Sendable () -> PodcastLabellingServices = { [services] in
            services
        }
        let restarted = WiltedMacModel(
            arguments: [], stateDirectoryOverride: fixture.directory,
            podcastPipelineRunnerFactory: { [runner = fixture.runner] in runner },
            podcastLabellingServicesFactory: restartedLabellingFactory,
            preferences: fixture.preferences, backgroundExecution: true
        )
        restarted.store = fixture.store
        restarted.configurePreparationPipeline(fixture.store, background: true)
        addTeardownBlock { [model = restarted] in await model.close() }
        let restartedSession = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })
        try await restarted.runOffPeakOpening(fixture.now, session: restartedSession, now: { fixture.now })
        let restartedInvocationCount = await fixture.runner.invocations
        XCTAssertEqual(restartedInvocationCount, 2, "a completed ticket is not called again after restart")
        let restartedRequestCount = await fixture.labeller?.requestCount
        XCTAssertEqual(restartedRequestCount, expectedSends, "a completed ticket sends no more provider requests after restart")
        let restartedAdCount = services.counter.count
        XCTAssertEqual(restartedAdCount, 1)
        let restartedTicket = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(restartedTicket?.state, .succeeded)
        XCTAssertEqual(restartedTicket?.attemptCount, 1)
        XCTAssertEqual(try restartedSession.history.load().count, 1)
    }

    func testMovedStartUsesSavedOptionsAndRejectsStaleAlarmAfterQuit() async throws {
        let fixture = try await makeFixture(labellerOutcome: .empty)
        addTeardownBlock { [model = fixture.model] in await model.close() }
        let session = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })
        let edited = offPeakWindow(start: 13 * 60 + 45, end: 15 * 60)
        fixture.model.setAutomationSettings(WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual, processingPolicy: edited,
            transcriptPolicy: .noLocalSTT, removeAds: fixture.policy.removeAds
        ))
        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })
        XCTAssertTrue(try session.history.load().isEmpty)
        let newStart = fixture.now.addingTimeInterval(75 * 60)
        try await fixture.model.runOffPeakOpening(newStart, session: session, now: { newStart })
        let ticket = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(ticket?.state, .succeeded)
        XCTAssertEqual(ticket?.attemptCount, 1)
        let saved = try XCTUnwrap(ticket?.policySnapshot)
        XCTAssertEqual(try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: saved), fixture.policy)
        XCTAssertEqual(try session.history.load().map(\.outcome), [.completed])
    }

    func testStopWhileTranscriptWorkerReturnsPreventsPaidRequest() async throws {
        try await checkWorkerStop(stage: "transcript", requests: 0)
        try await checkWorkerStop(stage: "transcript", requests: 0, transcriptCorrection: true)
    }

    func testStopWhileFinalWorkerReturnsPreventsSavingItsResult() async throws {
        try await checkWorkerStop(stage: "cut", requests: 1)
    }

    func testRevocationBeforeTheNextPollPreventsBothAdSubmissionAndSaving() async throws {
        try await checkWorkerStop(stage: "transcript", requests: 0, revoke: true)
        try await checkWorkerStop(stage: "transcript", requests: 0, revoke: true, transcriptCorrection: true)
        try await checkWorkerStop(stage: "cut", requests: 1, revoke: true)
    }

    private func checkWorkerStop(
        stage: String, requests: Int, revoke: Bool = false, transcriptCorrection: Bool = false
    ) async throws {
        let fixture = try await makeFixture(
            labellerOutcome: .empty, transcriptCorrection: transcriptCorrection
        )
        addTeardownBlock { [model = fixture.model] in await model.close() }
        if transcriptCorrection {
            let services = try XCTUnwrap(fixture.labellingServices)
            let correctionPreferences = TranscriptCorrectionPreferences(preferences: services.preferences.preferences)
            XCTAssertEqual(correctionPreferences.destination, .provider(.opencodeGoKey))
            XCTAssertTrue(correctionPreferences.isEnabled)
        }
        let revoked = fixture.directory.appendingPathComponent("test-access-revoked")
        await fixture.runner.stopWhenReturning(stage: stage, revokingAt: revoke ? revoked : nil)
        let session = WiltedBackgroundSession(directory: fixture.directory) {
            !FileManager.default.fileExists(atPath: revoked.path)
        }
        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })

        let sent = await fixture.labeller?.requestCount
        XCTAssertEqual(sent, requests)
        let adCount = fixture.labellingServices?.counter.count
        XCTAssertEqual(adCount, requests)
        let ticket = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(ticket?.state, .cancelled)
        let ready = try await fixture.store.readyRevision(for: fixture.episodeID)
        let revision = try XCTUnwrap(ready).revision
        let saved = try await fixture.store.preparationOutcome(for: fixture.episodeID, revisionID: revision.revisionID)
        XCTAssertNil(saved)
        let history = try session.history.load()
        XCTAssertEqual(history.map(\.outcome), [.stopped])
        XCTAssertEqual(history.first?.reason, revoke ? .disabled : .stoppedByUser)
        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })
        let afterRestart = await fixture.labeller?.requestCount
        XCTAssertEqual(afterRestart, requests)
    }

    func testDeferredMismatchRetrySendsNoCorrectionPairAndDoesNotResubmitBeforeDeadline() async throws {
        let fixture = try await makeFixture(
            labellerOutcome: .succeedsThenRateLimited,
            transcriptCorrection: true,
            mismatchFirstCut: true)
        addTeardownBlock { [model = fixture.model] in await model.close() }
        let services = try XCTUnwrap(fixture.labellingServices)
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: services.preferences.preferences)
        XCTAssertEqual(correctionPreferences.destination, .provider(.opencodeGoKey))
        XCTAssertTrue(correctionPreferences.isEnabled)
        let session = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })
        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })

        let workerStages = await fixture.runner.stageCounts
        XCTAssertEqual(workerStages["transcript"], 2, "a mismatch restarts the scheduled transcript stage")
        XCTAssertEqual(workerStages["cut"], 1, "the retry is deferred before another cut")
        let firstRequestCount = await fixture.labeller?.requestCount
        XCTAssertEqual(firstRequestCount, 2, "only the successful ad request and deferred retry are sent")
        let firstAdRequestCount = await fixture.labeller?.adRequestCount
        XCTAssertEqual(firstAdRequestCount, 2)
        XCTAssertEqual(services.counter.count, 2, "correction stays outside ad request accounting")
        let firstCorrectionCount = (firstRequestCount ?? 0) - (firstAdRequestCount ?? 0)
        XCTAssertEqual(firstCorrectionCount, 0, "scheduled work does not pay for a pair before retry admission")
        let journal = try await fixture.store.preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: fixture.episodeID))
        XCTAssertFalse(journal.contains { $0.status.step?.hasPrefix("transcript.correct") == true })
        let waitingTicket = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(waitingTicket?.state, .deferred)
        XCTAssertEqual(waitingTicket?.failureKind, WorkTicketDeferralReason.providerRateLimited.rawValue)
        XCTAssertNotNil(waitingTicket?.nextEligibleAt)
        XCTAssertEqual(try session.history.load().first?.outcome, .waiting)

        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })
        let repeatedRequestCount = await fixture.labeller?.requestCount
        XCTAssertEqual(repeatedRequestCount, 2, "a saved provider deadline blocks an immediate second request")
        XCTAssertEqual(try session.history.load().count, 1)
    }

    func testProviderWaitIsDurableAndDoesNotResubmitBeforeDeadline() async throws {
        let fixture = try await makeFixture(labellerOutcome: .rateLimited, transcriptCorrection: true)
        addTeardownBlock { [model = fixture.model] in await model.close() }
        let services = try XCTUnwrap(fixture.labellingServices)
        let correctionPreferences = TranscriptCorrectionPreferences(preferences: services.preferences.preferences)
        XCTAssertEqual(correctionPreferences.destination, .provider(.opencodeGoKey))
        XCTAssertTrue(correctionPreferences.isEnabled)
        let session = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })
        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })

        let firstRequestCount = await fixture.labeller?.requestCount
        XCTAssertEqual(firstRequestCount, 1)
        let firstAdRequestCount = await fixture.labeller?.adRequestCount
        XCTAssertEqual(firstAdRequestCount, 1)
        XCTAssertEqual(services.counter.count, 1)
        let waitingTicket = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertEqual(waitingTicket?.state, .deferred)
        XCTAssertEqual(waitingTicket?.failureKind, WorkTicketDeferralReason.providerRateLimited.rawValue)
        XCTAssertNotNil(waitingTicket?.nextEligibleAt)
        XCTAssertEqual(try session.history.load().first?.outcome, .waiting)

        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })
        let repeatedRequestCount = await fixture.labeller?.requestCount
        XCTAssertEqual(repeatedRequestCount, 1, "a saved provider deadline blocks an immediate second request")
        XCTAssertEqual(try session.history.load().count, 1)
    }

    func testWakingAfterProviderWaitBudgetKeepsOriginalWithoutAnotherRequest() async throws {
        let fixture = try await makeFixture(labellerOutcome: .empty)
        addTeardownBlock { [model = fixture.model] in await model.close() }
        let expired = Timestamp(min(fixture.now, Date()).addingTimeInterval(-86_400))
        let id = fixture.episodeID.rawValue
        let ticket = try await fixture.store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: id, requestSequence: 1, to: .running, at: expired
        )
        _ = try await fixture.store.deferRunningWorkTicket(
            subjectID: id, requestSequence: 1, attemptCount: ticket.attemptCount,
            until: Timestamp(expired.date.addingTimeInterval(120)), reason: .providerRateLimited, at: expired
        )
        let session = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })
        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })

        let sent = await fixture.labeller?.requestCount
        XCTAssertEqual(sent, 0)
        let saved = try await fixture.store.workTicket(kind: .podcastPreparation, subjectID: id)
        XCTAssertEqual(saved?.state, .succeeded)
        let event = try XCTUnwrap(session.history.load().first)
        XCTAssertEqual(event.outcome, .completed)
        XCTAssertEqual(event.reason, .originalKept)
    }

    func testCurrentOffPeakSettingDoesNotAuthorizeBareReservation() async throws {
        let fixture = try await makeFixture(savedPolicy: nil, ticketHasPolicy: false)
        addTeardownBlock { [model = fixture.model] in await model.close() }
        let defaults = fixture.model.automationSettings
        fixture.model.automationSettings = WiltedAutomationSettings(
            refreshPolicy: defaults.refreshPolicy, downloadPolicy: defaults.downloadPolicy,
            processingPolicy: fixture.processing, transcriptPolicy: defaults.transcriptPolicy,
            removeAds: defaults.removeAds
        )
        let session = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })

        try await fixture.model.runOffPeakOpening(fixture.now, session: session, now: { fixture.now })

        let invocationCount = await fixture.runner.invocations
        XCTAssertEqual(invocationCount, 0)
        let ticket = try await fixture.store.workTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue
        )
        XCTAssertNil(ticket?.policySnapshot)
        let history = try session.history.load()
        XCTAssertEqual(history.map(\.kind), [.schedule])
        XCTAssertEqual(history.map(\.reason), [.noWork])
    }

    func testFutureDeferralRecordsOnlyTheEmptyCheckAndOutsideWindowDoesNothing() async throws {
        let future = try await makeFixture(
            savedPolicy: offPeakWindow(start: 12 * 60 + 30, end: 23 * 60 + 59),
            notBefore: Date(timeIntervalSince1970: 2_000_000_000)
        )
        addTeardownBlock { [model = future.model] in await model.close() }
        let futureSession = WiltedBackgroundSession(directory: future.directory, enabled: { true })
        try await future.model.runOffPeakOpening(future.now, session: futureSession, now: { future.now })
        let futureInvocationCount = await future.runner.invocations
        XCTAssertEqual(futureInvocationCount, 0)
        let futureRows = try futureSession.history.load()
        XCTAssertEqual(futureRows.map(\.kind), [.schedule])
        XCTAssertEqual(futureRows.map(\.reason), [.noWork])

        let outside = try await makeFixture(processing: offPeakWindow(start: 1, end: 2))
        addTeardownBlock { [model = outside.model] in await model.close() }
        let outsideSession = WiltedBackgroundSession(directory: outside.directory, enabled: { true })
        try await outside.model.runOffPeakOpening(outside.now, session: outsideSession, now: { outside.now })
        let outsideInvocationCount = await outside.runner.invocations
        XCTAssertEqual(outsideInvocationCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyURL(in: outside.directory).path))
    }

    func testManualAndMismatchedSavedJobsAreNotAdmitted() async throws {
        let manual = try await makeFixture(processing: .manual)
        addTeardownBlock { [model = manual.model] in await model.close() }
        try await manual.model.runOffPeakOpening(
            manual.now,
            session: WiltedBackgroundSession(directory: manual.directory, enabled: { true }),
            now: { manual.now }
        )
        let manualInvocationCount = await manual.runner.invocations
        XCTAssertEqual(manualInvocationCount, 0)

        let stale = try await makeFixture(
            savedPolicy: offPeakWindow(start: 12 * 60 + 30, end: 23 * 60 + 59),
            ticketHasPolicy: false, savedSequence: 99
        )
        addTeardownBlock { [model = stale.model] in await model.close() }
        try await stale.model.runOffPeakOpening(
            stale.now,
            session: WiltedBackgroundSession(directory: stale.directory, enabled: { true }),
            now: { stale.now }
        )
        let staleInvocationCount = await stale.runner.invocations
        XCTAssertEqual(staleInvocationCount, 0)
        let staleTicket = try await stale.store.workTicket(
            kind: .podcastPreparation, subjectID: stale.episodeID.rawValue
        )
        XCTAssertNil(staleTicket?.policySnapshot)
    }

    func testWithdrawalAndPriorSuccessfulArtifactWithoutOutcomeAreNotReplayed() async throws {
        let withdrawn = try await makeFixture()
        addTeardownBlock { [model = withdrawn.model] in await model.close() }
        withdrawn.model.setDeferredPreparationWithdrawal(
            withdrawn.episodeID.rawValue, sequence: withdrawn.sequence, pending: true
        )
        try await withdrawn.model.runOffPeakOpening(
            withdrawn.now,
            session: WiltedBackgroundSession(directory: withdrawn.directory, enabled: { true }),
            now: { withdrawn.now }
        )
        let withdrawnInvocationCount = await withdrawn.runner.invocations
        XCTAssertEqual(withdrawnInvocationCount, 0)

        let prepared = try await makeFixture()
        addTeardownBlock { [model = prepared.model] in await model.close() }
        let storedReady = try await prepared.store.readyRevision(for: prepared.episodeID)
        let ready = try XCTUnwrap(storedReady)
        try await prepared.store.record(preparation: PreparationJournalEntry(
            id: PodcastPreparationPipeline.requestID(for: prepared.episodeID) + "|fixture-success",
            itemID: prepared.episodeID,
            requestID: PodcastPreparationPipeline.requestID(for: prepared.episodeID),
            status: try PreparationStatus(
                stage: .completed, detail: "Prepared previously", cancellable: false,
                terminalResult: try PreparationTerminalResult(
                    outcome: .succeeded, revisionID: ready.revisionID
                ), emittedAt: Timestamp(prepared.now)
            )
        ))
        let outcome = try await prepared.store.preparationOutcome(
            for: prepared.episodeID, revisionID: ready.revisionID
        )
        XCTAssertNil(outcome, "the regression is a successful artifact journal with no current outcome row")
        try await prepared.model.runOffPeakOpening(
            prepared.now,
            session: WiltedBackgroundSession(directory: prepared.directory, enabled: { true }),
            now: { prepared.now }
        )
        let preparedInvocationCount = await prepared.runner.invocations
        XCTAssertEqual(preparedInvocationCount, 0)
    }

    func testSkippedWindowOutcomesDistinguishYieldedWithdrawalHeldAndNotCurrent() async throws {
        let yielded = try await recordedSkipReason(
            makeSession: { WiltedBackgroundSession(directory: $0, enabled: { false }) },
            mutate: { _, _ in }
        )
        XCTAssertEqual(yielded?.outcome, .skipped)
        XCTAssertEqual(yielded?.failureReason, "yielded")

        let withdrawn = try await recordedSkipReason(
            makeSession: { WiltedBackgroundSession(directory: $0, enabled: { true }) },
            mutate: { model, candidate in
                model.setDeferredPreparationWithdrawal(
                    candidate.episode.id, sequence: candidate.ticket.requestSequence, pending: true
                )
            }
        )
        XCTAssertEqual(withdrawn?.outcome, .skipped)
        XCTAssertEqual(withdrawn?.failureReason, "withdrawn")

        let held = try await recordedSkipReason(
            makeSession: { WiltedBackgroundSession(directory: $0, enabled: { true }) },
            mutate: { model, candidate in
                model.possibleDuplicateHeldIDs = [candidate.episode.id]
            }
        )
        XCTAssertEqual(held?.outcome, .skipped)
        XCTAssertEqual(held?.failureReason, "held")

        let notCurrent = try await recordedSkipReason(
            makeSession: { WiltedBackgroundSession(directory: $0, enabled: { true }) },
            mutate: { model, _ in
                let current = model.automationSettings
                model.setAutomationSettings(WiltedAutomationSettings(
                    refreshPolicy: current.refreshPolicy, downloadPolicy: current.downloadPolicy,
                    processingPolicy: .manual, transcriptPolicy: current.transcriptPolicy,
                    removeAds: current.removeAds
                ))
            }
        )
        XCTAssertEqual(notCurrent?.outcome, .skipped)
        XCTAssertEqual(notCurrent?.failureReason, "not-current")
    }

    /// Runs one admitted candidate directly and returns the window-record
    /// episode its skip path wrote, so each reason stays distinguishable.
    private func recordedSkipReason(
        makeSession: (URL) -> WiltedBackgroundSession,
        mutate: (WiltedMacModel, WiltedBackgroundPreparationCandidate) -> Void
    ) async throws -> WiltedWindowRecord.Episode? {
        let fixture = try await makeFixture(labellerOutcome: .empty)
        addTeardownBlock { [model = fixture.model] in await model.close() }
        guard case let .offPeak(window) = fixture.processing else {
            XCTFail("Expected the saved Off-peak policy")
            return nil
        }
        let admitting = WiltedBackgroundSession(directory: fixture.directory, enabled: { true })
        let candidates = try await fixture.model.savedOffPeakPreparationCandidates(
            in: fixture.store, opening: fixture.now, window: window,
            session: admitting, now: fixture.now, members: nil
        )
        guard let candidate = candidates.first else {
            XCTFail("the fixture must admit one candidate")
            return nil
        }
        mutate(fixture.model, candidate)
        let session = makeSession(fixture.directory)
        try await fixture.model.runBackgroundPreparation(
            candidate,
            pipeline: try XCTUnwrap(fixture.model.podcastPreparationPipeline),
            store: fixture.store, session: session, now: { fixture.now }
        )
        let record = try WiltedWindowLedger(directory: fixture.directory).current(opening: fixture.now)
        return record?.episodes.first { $0.itemID == fixture.episodeID.rawValue }
    }

    private func correctionSenderFactory(
        for sender: any LabellerSending
    ) -> PodcastTranscriptCorrectionSenderFactory {
        { _ in sender }
    }

    private func makeFixture(
        processing: WiltedAutomationProcessingPolicy? = nil,
        savedPolicy: WiltedAutomationProcessingPolicy? = nil,
        ticketHasPolicy: Bool = true,
        savedSequence: Int? = nil,
        notBefore: Date? = nil,
        labellerOutcome: WiltedBackgroundFakeLabeller.Outcome? = nil,
        transcriptCorrection: Bool = false,
        mismatchFirstCut: Bool = false
    ) async throws -> Fixture {
        let directory = wiltedTemporaryDirectory("background-preparation")
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let now = Calendar.current.date(from: DateComponents(
            year: 2026, month: 12, day: 13, hour: 12, minute: 30
        )) ?? Date(timeIntervalSince1970: 1_797_181_800)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let feedURL = URL(string: "https://feeds.example.test/background-preparation.xml")!
        let enclosureURL = URL(string: "https://media.example.test/background-preparation.mp3")!
        let guid = "fixture-\(UUID().uuidString)"
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let labeller: WiltedBackgroundFakeLabeller?
        let labellingServices: PodcastLabellingServices?
        let labellingFactory: (@Sendable () -> PodcastLabellingServices)?
        if let labellerOutcome {
            let name = "WiltedBackgroundPreparationTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
            let labellerPreferences = AdLabellerPreferences(preferences: defaults)
            labellerPreferences.isEnabled = true
            labellerPreferences.setConfirmed(feedID: feedID.rawValue, true)
            let correctionPreferences = TranscriptCorrectionPreferences(preferences: defaults)
            if transcriptCorrection {
                correctionPreferences.destination = .provider(.opencodeGoKey)
                correctionPreferences.isEnabled = true
            } else {
                correctionPreferences.isEnabled = false
            }
            let sender = WiltedBackgroundFakeLabeller(outcome: labellerOutcome)
            let correctionSenderFactory: PodcastTranscriptCorrectionSenderFactory? = transcriptCorrection
                ? self.correctionSenderFactory(for: sender) : nil
            let services = PodcastLabellingServices(
                preferences: labellerPreferences,
                counter: LabellerRequestCounter(preferences: defaults, now: { now }),
                keyStore: InMemoryLabellerKeyStore(key: "fixture-only-label-key"), sender: sender,
                transcriptCorrectionSenderFactory: correctionSenderFactory
            )
            labeller = sender
            labellingServices = services
            labellingFactory = { services }
        } else {
            labeller = nil
            labellingServices = nil
            labellingFactory = nil
        }
        let runner = WiltedBackgroundNoOpPreparationRunner(
            directory: directory, mismatchFirstCut: mismatchFirstCut)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            podcastPipelineRunnerFactory: { [runner] in runner },
            podcastLabellingServicesFactory: labellingFactory,
            preferences: preferences, backgroundExecution: true
        )
        let settings = model.automationSettings
        let chosenProcessing = processing ?? offPeakWindow(start: 12 * 60 + 30, end: 23 * 60 + 59)
        model.automationSettings = WiltedAutomationSettings(
            refreshPolicy: settings.refreshPolicy, downloadPolicy: settings.downloadPolicy,
            processingPolicy: chosenProcessing, transcriptPolicy: settings.transcriptPolicy,
            removeAds: labellerOutcome != nil || settings.removeAds
        )
        preferences.set(
            try JSONEncoder().encode(model.automationSettings), forKey: WiltedMacModel.automationSettingsPreferenceKey
        )
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: guid, enclosureURL: enclosureURL
        )
        let timestamp = Timestamp(now)
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Fixture", createdAt: timestamp
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: timestamp))
        try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
            episodeID: episodeID, guid: guid, feedID: feedID, feedURL: feedURL, enclosureURL: enclosureURL,
            directory: directory, store: store, created: timestamp
        )

        model.store = store
        model.configurePreparationPipeline(store, background: true)
        let sequence = 1
        let snapshot = WiltedMacModel.preparationPolicySnapshot(
            from: model.automationSettings, feedID: feedID.rawValue, preferences: preferences
        )
        let policyData = try JSONEncoder().encode(snapshot)
        let processingData = try JSONEncoder().encode(chosenProcessing)
        try await store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: episodeID.rawValue,
            policySnapshot: ticketHasPolicy ? policyData : nil,
            processingPolicy: ticketHasPolicy ? processingData : nil,
            requestedAt: timestamp, requestSequence: sequence
        )
        if let savedPolicy {
            WiltedMacModel.persistDeferredAutomaticPreparations([.init(
                episodeID: episodeID.rawValue, processingPolicy: savedPolicy,
                policySnapshot: snapshot, notBefore: notBefore, requestSequence: savedSequence ?? sequence
            )], to: preferences)
        }
        return Fixture(
            directory: directory, store: store, model: model, preferences: preferences,
            episodeID: episodeID, feedID: feedID, sequence: sequence,
            processing: chosenProcessing, policy: snapshot, runner: runner,
            labeller: labeller, labellingServices: labellingServices, now: now
        )
    }

    private func offPeakWindow(start: Int, end: Int) -> WiltedAutomationProcessingPolicy {
        func local(_ minuteOfDay: Int) -> WiltedAutomationLocalTime {
            WiltedAutomationLocalTime(hour: minuteOfDay / 60, minute: minuteOfDay % 60)!
        }
        return .offPeak(WiltedAutomationOffPeakWindow(start: local(start), end: local(end))!)
    }

    private func historyURL(in directory: URL) -> URL {
        directory.appendingPathComponent("background-processing-history.json")
    }
}
