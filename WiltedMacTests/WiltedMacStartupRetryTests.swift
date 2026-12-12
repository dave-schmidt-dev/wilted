import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

extension WiltedMacPreparationRecoveryTests {
    func testDeferredCancellationSurvivesRelaunchWithoutTheImmediateTicketWrite() async throws {
        let deadline = try startupDate(day: 15, hour: 4, minute: 30)
        let processing = try JSONEncoder().encode(startupWindow())
        let runner = RecoveryInterruptingRunner()
        let (model, store, ids) = try await fixture([
            Job(name: "episode-stop", sequence: 41, state: .deferred,
                processing: processing, nextEligible: Timestamp(deadline)),
            Job(name: "waiting-stop", sequence: 42, processing: processing, nextEligible: Timestamp(deadline))
        ], runner: runner)
        model.stopTicketDrainTicker()
        model.stopAutomationTicker()
        let episodeID = try XCTUnwrap(ids["episode-stop"])
        let waitingID = try XCTUnwrap(ids["waiting-stop"])
        let waiting = try XCTUnwrap(model.preparationQueue.entries.first { $0.id == waitingID })
        let saved = model.deferredAutomaticPreparations
        XCTAssertEqual(Set(saved.map(\.episodeID)), Set(ids.values))
        WiltedMacModel.persistDeferredAutomaticPreparations(saved, to: model.preferences)

        // Model a quit before the asynchronous store write can be submitted.
        model.store = nil
        model.cancelEpisodePreparation(try episode(episodeID, in: model))
        model.cancelWaitingPreparation(waiting)
        XCTAssertTrue(model.preparationQueue.entries.isEmpty)
        XCTAssertTrue(model.deferredAutomaticPreparations.isEmpty)
        XCTAssertTrue(WiltedMacModel.loadDeferredAutomaticPreparations(from: model.preferences).isEmpty)
        let beforeRelaunch = try await startupTicket(episodeID, store: store)
        let waitingBeforeRelaunch = try await startupTicket(waitingID, store: store)
        XCTAssertEqual(beforeRelaunch.state, .deferred)
        XCTAssertEqual(waitingBeforeRelaunch.state, .pending)

        let relaunched = WiltedMacModel(arguments: [], stateDirectoryOverride: model.libraryURL.deletingLastPathComponent(),
            podcastPipelineRunnerFactory: { runner }, preferences: model.preferences)
        addTeardownBlock { await relaunched.close() }
        await model.close()
        relaunched.startStoreBootstrap()
        await relaunched.waitForStoreBootstrap()
        relaunched.stopTicketDrainTicker()
        relaunched.stopAutomationTicker()
        let reopened = try XCTUnwrap(relaunched.store)
        await relaunched.parkDeferredPreparationTickets()
        relaunched.startEligibleAutomaticPreparations(at: deadline)
        for original in [beforeRelaunch, waitingBeforeRelaunch] {
            let ticket = try await startupTicket(original.subjectID, store: reopened)
            XCTAssertEqual(ticket.state, .cancelled)
            XCTAssertEqual(ticket.requestSequence, original.requestSequence)
            XCTAssertEqual(ticket.attemptCount, 0)
            XCTAssertNil(relaunched.podcastPreparationTasks[original.subjectID])
            XCTAssertFalse(relaunched.preparationQueue.entries.contains { $0.id == original.subjectID })
        }
        XCTAssertTrue(WiltedMacModel.deferredPreparationWithdrawals(from: relaunched.preferences).isEmpty)
        let starts = await runner.starts
        XCTAssertEqual(starts, 0)
    }

    func testLateDeferredCancellationLeavesNewerExplicitPreparationQueued() async throws {
        let deadline = try startupDate(day: 15, hour: 4, minute: 30)
        let runner = RecoveryInterruptingRunner()
        let (model, store, ids) = try await fixture([
            Job(name: "prepare-after-stop", sequence: 43, state: .deferred, nextEligible: Timestamp(deadline))
        ], runner: runner)
        model.stopTicketDrainTicker()
        model.stopAutomationTicker()
        let id = try XCTUnwrap(ids["prepare-after-stop"])
        let old = try await startupTicket(id, store: store)
        model.store = nil
        model.cancelEpisodePreparation(try episode(id, in: model))
        XCTAssertTrue(model.hasDeferredPreparationWithdrawal(id, sequence: old.requestSequence))
        model.store = store
        model.prepareEpisode(try episode(id, in: model))
        var queued = try await startupTicket(id, store: store)
        for _ in 0..<100 where queued.requestSequence == old.requestSequence {
            try await Task.sleep(for: .milliseconds(20))
            queued = try await startupTicket(id, store: store)
        }
        XCTAssertGreaterThan(queued.requestSequence, old.requestSequence)
        XCTAssertEqual(queued.state, .pending)
        await model.acknowledgeDeferredPreparationWithdrawal(id, sequence: old.requestSequence, in: store)
        let afterWithdrawal = try await startupTicket(id, store: store)
        XCTAssertEqual(afterWithdrawal, queued)
        XCTAssertFalse(model.hasDeferredPreparationWithdrawal(id, sequence: old.requestSequence))
        XCTAssertTrue(model.preparationQueue.entries.contains { $0.id == id })

        model.preparationGateForTesting.release()
        await model.waitForPodcastPreparationOperationsForTesting()
        let finished = try await startupTicket(id, store: store)
        XCTAssertEqual(finished.requestSequence, queued.requestSequence)
        XCTAssertEqual(finished.state, .failed, "The explicit worker ran and reported its startup error")
        let starts = await runner.starts
        XCTAssertEqual(starts, 1)
    }

    func testBootstrapPassesForcedRedownloadExclusionIntoPreparationRecovery() async throws {
        let policy = try startupWindow()
        let obsolete = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        let (model, store, ids) = try await fixture([
            Job(name: "bootstrap-forced", sequence: 15),
            Job(name: "forced-legacy-preference", sequence: 16, snapshot: nil)
        ], forcedRedownload: ["bootstrap-forced", "forced-legacy-preference"], deferrals: { ids in
            [.init(episodeID: ids["forced-legacy-preference"]!, processingPolicy: policy,
                   policySnapshot: obsolete, requestSequence: 16)]
        })
        let id = ids["bootstrap-forced"]!
        XCTAssertNil(model.podcastPreparationTasks[id], "A forced redownload cannot prepare its old source at launch")
        XCTAssertEqual(model.episodes.first(where: { $0.id == id })?.downloadState, .completed,
            "The intact old source stays otherwise eligible, so exclusion must come from bootstrap")
        let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: id)
        XCTAssertEqual(ticket?.requestSequence, 15)
        XCTAssertEqual(ticket?.attemptCount, 0)
        XCTAssertNotNil(ticket?.policySnapshot, "The existing admitted policy stays on its ticket")
        let legacyID = try XCTUnwrap(ids["forced-legacy-preference"])
        let bareTicket = try await startupTicket(legacyID, store: store)
        XCTAssertEqual(bareTicket.requestSequence, 16)
        XCTAssertNil(bareTicket.policySnapshot, "A forced replacement must not import its obsolete policy")
        XCTAssertNil(model.podcastPreparationTasks[legacyID])
        XCTAssertTrue(WiltedMacModel.loadDeferredAutomaticPreparations(from: model.preferences).isEmpty)
    }

    func testStartupInterruptionWaitsForTheSavedWindowAcrossRelaunchAndExhausts() async throws {
        let first = try startupDate(day: 15, hour: 4, minute: 50)
        let policy = try startupWindow()
        let worker = wiltedTemporaryDirectory("startup-interruption-worker").appendingPathComponent("worker.sh")
        try """
            printf x >> "$0.launches"
            printf '%s\\n' 'Exception ignored error evaluating path:' \\
              'Traceback (most recent call last):' 'File "<frozen getpath>", line 353, in <module>' \\
              'InterruptedError: [Errno 4] Interrupted system call' \\
              'Fatal Python error: error evaluating path' 'Python runtime state: core initialized' >&2
            exit 1
            """.write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker), retrySleep: { _ in })
        let (model, store, ids) = try await fixture([
            Job(name: "scheduled", sequence: 10, state: .failed),
            Job(name: "other", sequence: 11, state: .failed)
        ], holdGate: false, runner: runner)
        model.stopTicketDrainTicker()
        model.stopAutomationTicker()
        setStartupPolicy(policy, model: model)
        installStartupPipeline(model, store: store, runner: runner, now: first)
        let id = ids["scheduled"]!
        model.admitAutomaticPreparation(for: try episode(id, in: model), at: first)
        await model.waitForPodcastPreparationOperationsForTesting()
        let parked = try await startupTicket(id, store: store)
        XCTAssertEqual(parked.state, .deferred)
        XCTAssertEqual(parked.attemptCount, 1)
        XCTAssertEqual(parked.nextEligibleAt, Timestamp(first.addingTimeInterval(900)))
        XCTAssertEqual(parked.failureKind, WorkTicketStartupInterruption.interrupted.rawValue)
        XCTAssertEqual(model.preparationQueue.entries.map(\.id), [id])
        XCTAssertEqual(try episode(id, in: model).preparationState,
                       .preparing(stage: WiltedMacModel.startupRetryStage))
        XCTAssertNotNil(model.startupRetryHelp(for: id))
        XCTAssertNil(LabellingWait(parked))
        let requestID = PodcastPreparationPipeline.requestID(for: try ItemID(rawValue: id))
        let attempt = try PreparationAttemptIdentity(requestSequence: parked.requestSequence, attemptCount: 1)
        let journal = try await store.preparationJournal(for: requestID, attempt: attempt)
        XCTAssertEqual(journal.map(\.status.step), ["pipeline.start"])
        XCTAssertFalse(journal.contains { $0.status.terminal })

        let otherID = ids["other"]!
        model.prepareEpisode(try episode(otherID, in: model))
        await model.waitForPodcastPreparationOperationsForTesting()
        let other = try await startupTicket(otherID, store: store)
        XCTAssertEqual(other.attemptCount, 1, "a parked retry leaves the gate available")
        XCTAssertEqual(other.state, .failed, "explicit Prepare never parks")

        setStartupPolicy(.manual, model: model, removeAds: true)
        let relaunched = WiltedMacModel(arguments: [], stateDirectoryOverride: model.libraryURL.deletingLastPathComponent(),
            podcastPipelineRunnerFactory: { runner }, preferences: model.preferences)
        addTeardownBlock { await relaunched.close() }
        await model.close()
        relaunched.startStoreBootstrap()
        await relaunched.waitForStoreBootstrap()
        relaunched.stopAutomationTicker()
        relaunched.stopTicketDrainTicker()
        let reopened = try XCTUnwrap(relaunched.store)
        let recovered = try await startupTicket(id, store: reopened)
        XCTAssertEqual(recovered, parked)
        let afterRestart = try await reopened.preparationJournal(for: requestID, attempt: attempt)
        XCTAssertFalse(afterRestart.contains { $0.status.terminal })
        relaunched.startEligibleAutomaticPreparations(at: first)
        relaunched.startEligibleAutomaticPreparations(at: first.addingTimeInterval(900))
        XCTAssertNil(relaunched.podcastPreparationTasks[id], "Neither the open window nor the deadline alone suffices")

        let second = try startupDate(day: 16, hour: 4, minute: 0)
        installStartupPipeline(relaunched, store: reopened, runner: runner, now: second)
        relaunched.startEligibleAutomaticPreparations(at: second)
        relaunched.startEligibleAutomaticPreparations(at: second)
        await relaunched.waitForPodcastPreparationOperationsForTesting()
        let secondWait = try await startupTicket(id, store: reopened)
        XCTAssertEqual(secondWait.state, .deferred)
        XCTAssertEqual(secondWait.attemptCount, 2)
        XCTAssertEqual(secondWait.nextEligibleAt, Timestamp(second.addingTimeInterval(3_600)))
        XCTAssertEqual(secondWait.requestSequence, parked.requestSequence)
        XCTAssertEqual(secondWait.policySnapshot, parked.policySnapshot)
        XCTAssertEqual(secondWait.processingPolicy, parked.processingPolicy)
        XCTAssertNil(secondWait.deferralCount)

        let third = try startupDate(day: 17, hour: 4, minute: 0)
        installStartupPipeline(relaunched, store: reopened, runner: runner, now: third)
        relaunched.startEligibleAutomaticPreparations(at: third)
        await relaunched.waitForPodcastPreparationOperationsForTesting()
        let failed = try await startupTicket(id, store: reopened)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.attemptCount, 3)
        XCTAssertEqual(failed.requestSequence, parked.requestSequence)
        XCTAssertEqual(relaunched.preparationFailureCauses[id], "Preparation worker could not start")
        XCTAssertFalse(relaunched.isDeferredForOffPeak(id))
        let launches = try Data(contentsOf: worker.appendingPathExtension("launches"))
        XCTAssertEqual(launches.count, 12, "three launches each for three scheduled runs and a manual run")
    }

    func testBootstrapPreferenceMustMatchBareReservationAndCannotBypassDeadline() async throws {
        let date = try startupDate(day: 15, hour: 4, minute: 45)
        let policy = try startupWindow()
        let snapshot = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        let (model, store, ids) = try await fixture([
            Job(name: "matched", sequence: 21, snapshot: nil, nextEligible: Timestamp(date)),
            Job(name: "stale", sequence: 22, snapshot: nil, nextEligible: Timestamp(date)),
            Job(name: "ambiguous", sequence: 23, snapshot: nil, nextEligible: Timestamp(date)),
            Job(name: "legacy-only", sequence: 24, state: .cancelled, snapshot: nil)
        ], deferrals: { ids in
            [
                .init(episodeID: ids["matched"]!, processingPolicy: policy, policySnapshot: snapshot,
                      requestSequence: 21),
                .init(episodeID: ids["stale"]!, processingPolicy: policy, policySnapshot: snapshot,
                      requestSequence: 20),
                .init(episodeID: ids["ambiguous"]!, processingPolicy: policy, policySnapshot: snapshot),
                .init(episodeID: ids["legacy-only"]!, processingPolicy: policy, policySnapshot: snapshot)
            ]
        })
        let matched = try await startupTicket(ids["matched"]!, store: store)
        XCTAssertEqual(matched.state, .pending)
        XCTAssertEqual(matched.nextEligibleAt, Timestamp(date))
        XCTAssertEqual(try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self,
            from: XCTUnwrap(matched.policySnapshot)), snapshot)
        XCTAssertEqual(model.deferredAutomaticPreparations.map(\.episodeID), [ids["matched"]!])
        model.restoreDeferredAutomaticPreparations(at: date)
        model.startEligibleAutomaticPreparations(at: date.addingTimeInterval(-60))
        XCTAssertTrue(model.podcastPreparationTasks.isEmpty)
        let stale = try await startupTicket(ids["stale"]!, store: store)
        let ambiguous = try await startupTicket(ids["ambiguous"]!, store: store)
        let cancelled = try await startupTicket(ids["legacy-only"]!, store: store)
        XCTAssertNil(stale.policySnapshot)
        XCTAssertNil(ambiguous.policySnapshot)
        XCTAssertEqual(cancelled.state, .cancelled)
    }

    func testStartupRetryAtAnInWindowDeadlineAndPrepareNowUsesFreshAuthority() async throws {
        let first = try startupDate(day: 15, hour: 4, minute: 10)
        let runner = RecoveryInterruptingRunner()
        let (model, store, ids) = try await fixture(
            [Job(name: "in-window", sequence: 10, state: .failed),
             Job(name: "cancelled", sequence: 11, state: .failed),
             Job(name: "held", sequence: 12, state: .failed)], holdGate: false, runner: runner)
        model.stopTicketDrainTicker()
        model.stopAutomationTicker()
        setStartupPolicy(try startupWindow(), model: model)
        installStartupPipeline(model, store: store, runner: runner, now: first)
        let id = ids["in-window"]!
        model.admitAutomaticPreparation(for: try episode(id, in: model), at: first)
        await model.waitForPodcastPreparationOperationsForTesting()
        let parked = try await startupTicket(id, store: store)
        XCTAssertEqual(parked.state, .deferred)
        let deadline = first.addingTimeInterval(900)
        installStartupPipeline(model, store: store, runner: runner, now: deadline)
        model.startEligibleAutomaticPreparations(at: deadline.addingTimeInterval(-1))
        XCTAssertTrue(model.podcastPreparationTasks.isEmpty)
        model.startEligibleAutomaticPreparations(at: deadline)
        model.startEligibleAutomaticPreparations(at: deadline)
        await model.waitForPodcastPreparationOperationsForTesting()
        let second = try await startupTicket(id, store: store)
        XCTAssertEqual(second.attemptCount, 2)
        XCTAssertEqual(second.requestSequence, parked.requestSequence)

        XCTAssertTrue(model.prepareDeferredEpisodeNow(try episode(id, in: model)))
        await model.waitForPodcastPreparationOperationsForTesting()
        let manual = try await startupTicket(id, store: store)
        XCTAssertGreaterThan(manual.requestSequence, second.requestSequence)
        XCTAssertEqual(manual.state, .failed)
        XCTAssertEqual(manual.attemptCount, 1)
        XCTAssertNil(manual.processingPolicy)
        XCTAssertNil(manual.nextEligibleAt)

        let cancelledID = ids["cancelled"]!
        model.admitAutomaticPreparation(for: try episode(cancelledID, in: model), at: deadline)
        await model.waitForPodcastPreparationOperationsForTesting()
        XCTAssertTrue(model.isDeferredForOffPeak(cancelledID))
        model.cancelEpisodePreparation(try episode(cancelledID, in: model))
        XCTAssertFalse(model.isDeferredForOffPeak(cancelledID))
        var cancelled = try await startupTicket(cancelledID, store: store)
        for _ in 0..<100 where cancelled.state != .cancelled {
            await Task.yield()
            cancelled = try await startupTicket(cancelledID, store: store)
        }
        XCTAssertEqual(cancelled.state, .cancelled)
        await model.parkDeferredPreparationTickets()
        model.startEligibleAutomaticPreparations(at: try startupDate(day: 16, hour: 4, minute: 0))
        XCTAssertNil(model.podcastPreparationTasks[cancelledID])
        let workerStarts = await runner.starts
        XCTAssertEqual(workerStarts, 4)

        let heldID = try XCTUnwrap(ids["held"])
        model.admitAutomaticPreparation(for: try episode(heldID, in: model), at: deadline)
        await model.waitForPodcastPreparationOperationsForTesting()
        XCTAssertEqual(try episode(heldID, in: model).preparationState, .preparing(stage: WiltedMacModel.startupRetryStage))
        model.possibleDuplicateHeldIDs = [heldID]
        model.startEligibleAutomaticPreparations(at: deadline.addingTimeInterval(900))
        XCTAssertNil(model.podcastPreparationTasks[heldID])
        XCTAssertFalse(model.deferredAutomaticPreparations.contains { $0.episodeID == heldID })
        XCTAssertFalse(model.preparationQueue.entries.contains { $0.id == heldID })
        XCTAssertEqual(try episode(heldID, in: model).preparationState, .notPrepared)
    }

    func testStartupRetrySucceedsAtTheFirstEligibleOffPeakTick() async throws {
        let first = try startupDate(day: 15, hour: 4, minute: 10)
        let retryAt = first.addingTimeInterval(900)
        let runner = RecoveryRetrySuccessRunner()
        let (model, store, ids) = try await fixture(
            [Job(name: "retry-success", sequence: 10, state: .failed)], holdGate: false, runner: runner)
        let id = try XCTUnwrap(ids["retry-success"])
        model.stopTicketDrainTicker()
        model.stopAutomationTicker()
        let policy = try startupWindow()
        setStartupPolicy(policy, model: model)
        installStartupPipeline(model, store: store, runner: runner, now: first)
        model.admitAutomaticPreparation(for: try episode(id, in: model), at: first)
        await model.waitForPodcastPreparationOperationsForTesting()

        let parked = try await startupTicket(id, store: store)
        XCTAssertEqual(parked.state, .deferred)
        XCTAssertEqual(parked.attemptCount, 1)
        XCTAssertEqual(parked.nextEligibleAt, Timestamp(retryAt))
        XCTAssertEqual(parked.failureKind, WorkTicketStartupInterruption.interrupted.rawValue)
        XCTAssertEqual(try JSONDecoder().decode(WiltedAutomationProcessingPolicy.self,
            from: XCTUnwrap(parked.processingPolicy)), policy)
        XCTAssertTrue(model.isDeferredForOffPeak(id))
        XCTAssertNotNil(model.startupRetryHelp(for: id))

        setStartupPolicy(.manual, model: model)
        installStartupPipeline(model, store: store, runner: runner, now: retryAt)
        model.startEligibleAutomaticPreparations(at: retryAt.addingTimeInterval(-1))
        XCTAssertNil(model.podcastPreparationTasks[id])
        let startsBeforeDeadline = await runner.starts
        XCTAssertEqual(startsBeforeDeadline, 1)
        model.startEligibleAutomaticPreparations(at: retryAt)
        XCTAssertNotNil(model.podcastPreparationTasks[id])
        model.startEligibleAutomaticPreparations(at: retryAt)
        await model.waitForPodcastPreparationOperationsForTesting()

        let succeeded = try await startupTicket(id, store: store)
        XCTAssertEqual(succeeded.state, .succeeded)
        XCTAssertEqual(succeeded.requestSequence, parked.requestSequence)
        XCTAssertEqual(succeeded.attemptCount, 2)
        XCTAssertNil(succeeded.nextEligibleAt)
        XCTAssertNil(succeeded.failureKind)
        XCTAssertTrue(try episode(id, in: model).preparationState.isPrepared)
        XCTAssertFalse(model.isDeferredForOffPeak(id))
        XCTAssertNil(model.startupRetryHelp(for: id))
        XCTAssertTrue(model.preparationQueue.entries.isEmpty)

        model.startEligibleAutomaticPreparations(at: try startupDate(day: 16, hour: 4, minute: 0))
        XCTAssertNil(model.podcastPreparationTasks[id])
        await model.waitForPodcastPreparationOperationsForTesting()
        let starts = await runner.starts
        XCTAssertEqual(starts, 2)
        let itemID = try ItemID(rawValue: id)
        let requestID = PodcastPreparationPipeline.requestID(for: itemID)
        let journal = try await store.preparationJournal(for: requestID)
        let terminals = journal.filter { $0.status.terminal }
        XCTAssertEqual(terminals.count, 1)
        let terminal = try XCTUnwrap(terminals.first?.status)
        XCTAssertEqual(terminal.attempt, try PreparationAttemptIdentity(
            requestSequence: parked.requestSequence, attemptCount: 2))
        XCTAssertEqual(terminal.terminalResult?.outcome, .succeeded)
        let revisionID = try XCTUnwrap(terminal.terminalResult?.revisionID)
        let ready = try await store.readyRevision(for: itemID, revisionID: revisionID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(ready).mediaURL.path))
    }

    private func startupWindow() throws -> WiltedAutomationProcessingPolicy {
        .offPeak(try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: WiltedAutomationLocalTime(hour: 4, minute: 0)!,
            end: WiltedAutomationLocalTime(hour: 5, minute: 0)!)))
    }

    private func startupDate(day: Int, hour: Int, minute: Int) throws -> Date {
        try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: 2035, month: 1, day: day, hour: hour, minute: minute)))
    }

    private func episode(_ id: String, in model: WiltedMacModel) throws -> WiltedMacEpisode {
        try XCTUnwrap(model.episodes.first { $0.id == id })
    }

    private func startupTicket(_ id: String, store: LocalLibraryStore) async throws -> WorkTicket {
        let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: id)
        return try XCTUnwrap(ticket)
    }

    private func setStartupPolicy(_ processing: WiltedAutomationProcessingPolicy, model: WiltedMacModel,
                                  removeAds: Bool = false) {
        model.setAutomationSettings(WiltedAutomationSettings(refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: processing, transcriptPolicy: .noLocalSTT, removeAds: removeAds))
    }

    private func installStartupPipeline(_ model: WiltedMacModel, store: LocalLibraryStore,
                                        runner: any PodcastPipelineRunning, now: Date) {
        model.podcastPreparationPipeline = PodcastPreparationPipeline(store: store,
            workDirectory: model.mediaDirectory.appendingPathComponent("preparation", isDirectory: true),
            runner: runner, now: { now }, appVersion: nil)
    }
}

private actor RecoveryInterruptingRunner: PodcastPipelineRunning {
    private(set) var starts = 0
    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        starts += 1
        throw PodcastPreparationError.workerStartupInterrupted
    }
}

private actor RecoveryRetrySuccessRunner: PodcastPipelineRunning {
    private(set) var starts = 0

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        starts += 1
        if starts == 1 { throw PodcastPreparationError.workerStartupInterrupted }
        let payload = try JSONSerialization.jsonObject(with: request) as? [String: Any]
        let audioPath = try XCTUnwrap(payload?["audioPath"] as? String)
        return try JSONSerialization.data(withJSONObject: [
            "ok": true, "protocolVersion": 2, "timing": "none",
            "audioPath": audioPath, "audioChanged": false,
            "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()] as [String: Any],
        ])
    }
}
