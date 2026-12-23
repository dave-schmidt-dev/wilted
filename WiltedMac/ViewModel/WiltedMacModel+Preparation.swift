import Foundation
import Observation
import AppKit
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

#if WILTED_CLOUDKIT_LIVE
import CloudKit
#endif

extension WiltedMacModel {
    /// Crosses one work-ticket state transition into the store's actor-isolated
    /// ticket table. Best-effort and fire-and-forget by design: the in-memory
    /// projection (`preparationRequestSequences`) is already what the reader
    /// sees and what orders the gate, so a store-less model or a call that
    /// throws must not fail or block the caller -- it only fails to make this
    /// one transition durable yet. A ticket a launch could not write here is
    /// recreated (as `.pending`) by the next successful
    /// `reconcileWorkTickets(in:)` pass instead, which is what keeps a
    /// store-less request from being lost outright rather than merely
    /// delayed.
    ///
    /// An admission is the one exception to normal forward-only transitions:
    /// a newer request sequence atomically replaces a terminal attempt's
    /// policy and stale failure/run metadata in the same durable row. Within
    /// that new sequence, subsequent transitions remain forward-only and its
    /// policy stays immutable.
    /// The work-ticket durability log. A rejected or failed transition write
    /// is not silent: it lands here at `.warning`, retrievable with
    /// `log show --predicate 'subsystem BEGINSWITH "com.zerodelta.wilted" AND processImagePath BEGINSWITH "/Applications/"'`.
    static let workTicketLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "WorkTicket")
    static let playbackLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Playback")

    /// Removes the advertisements and synchronises the transcript.
    ///
    /// Runs automatically once a download lands, and manually from the row for
    /// an episode that was downloaded before preparation existed or whose last
    /// attempt failed. Every stage is reported as it happens: the speech and
    /// classification passes take minutes, and a silent window is
    /// indistinguishable from a hung one.
    ///
    /// `automatic` is set by every caller that is not the owner pressing a
    /// button; such work leaves a possible-duplicate flag alone.
    func prepareEpisode(_ episode: WiltedMacEpisode, automatic: Bool = false) {
#if canImport(WiltedProducer)
        guard !isClosingTemporaryState else { return }
        if automatic, automaticWorkIsHeld(episode.id) {
            abandonAutomaticPreparation(for: episode.id)
            return
        }
        if !automatic, preparesWithoutLocalAudio(episode) {
            trackCloudPreparationOperation { [weak self] in
                await self?.prepareKeptUndownloadedEpisode(episode)
            }
            return
        }
        if prepareEpisode(
            episode, policySnapshot: preparationPolicySnapshot(for: episode), automatic: automatic
        ) { removeDeferredAutomaticPreparation(episode.id, leaveQueue: false, preservePreference: true) }
#endif
    }

    @discardableResult
    func prepareEpisode(
        _ episode: WiltedMacEpisode,
        policySnapshot: PodcastPreparationPolicySnapshot,
        again: PodcastPrepareAgainCandidate? = nil,
        keepsReady: Bool = false,
        automatic: Bool = false,
        processingPolicy: WiltedAutomationProcessingPolicy? = nil,
        at scheduledAt: Date? = nil,
        offPeakDispatch: WiltedOffPeakDispatchContext? = nil
    ) -> Bool {
#if canImport(WiltedProducer)
        guard !isClosingTemporaryState, podcastPreparationTasks[episode.id] == nil else { return false }
        let windowRecord = WiltedOffPeakEpisodeRecord(directory: libraryURL.deletingLastPathComponent(), opening: offPeakDispatch?.opening, itemID: episode.id, title: episode.title)
        let effectiveProcessingPolicy = processingPolicy
            ?? (automatic ? Self.loadAutomationSettings(from: preferences).processingPolicy : nil)
        let automaticOffPeak = automatic && effectiveProcessingPolicy?.isOffPeak == true
        if automaticOffPeak {
            guard let offPeakDispatch, let effectiveProcessingPolicy,
                  offPeakMemberIsCurrent(
                    offPeakDispatch, subjectID: episode.id,
                    processingPolicy: effectiveProcessingPolicy, at: offPeakDispatch.now()
                  ) else { return false }
            // Off-peak windows never start Cloud work; only flagged local takeovers run while Cloud is selected.
            if Self.loadAutomationSettings(from: preferences).transcriptionModel.isCloud,
               !policySnapshot.isCloudLimitTakeover { return false }
        }
        // Every automatic start passes this one check; the owner's own Prepare never does.
        if automatic, automaticWorkIsHeld(episode.id) || episode.preparationState.isPrepared { return false }
        if fixtureMode {
            clearPreparationPreference(for: episode.id)
            // No worker in fixture mode; the row still has to leave the state
            // it was in, so a UI test can tell a live control from a drawn one.
            startProjectedProcessorRun(for: episode)
            updateEpisode(episode.id) { $0.preparationState = .preparing(stage: "Preparing…") }
            podcastPreparationTasks[episode.id] = Task { [weak self] in
                defer {
                    self?.podcastPreparationTasks[episode.id] = nil
                    self?.finishProjectedProcessorRun(for: episode.id)
                }
                await Task.yield()
                self?.updateEpisode(episode.id) { $0.preparationState = .failed("No preparation worker in fixture mode") }
            }
            return true
        }
        guard let pipeline = podcastPreparationPipeline,
              let itemID = try? ItemID(rawValue: episode.id) else { return false }
        if (!automatic || processingPolicy == nil),
           deferredAutomaticPreparations.contains(where: { $0.episodeID == episode.id }) {
            reservePreparationRequest(for: episode.id)
        }
        // Whether this run waits is decided now, so the row can say so now and the
        // Larder can list it in the order it will run. The gate is asked, and so is
        // this process: a run reaches `admit()` one main-actor hop after it starts,
        // so two downloads landing together could both find the gate free. A task
        // already in the table precedes this one (the guard above refused this
        // episode); if it is leaving, this run is admitted at once and the row is
        // corrected below rather than left waiting.
        let queued = preparationGate.isBusy || !podcastPreparationTasks.isEmpty
            || articlePreparationIsPending
        let restoringFullEpisode = again != nil && !policySnapshot.removeAds
        // An explicit re-preparation never takes a Ready episode out of Ready: a cut
        // is staged beside its old cut, and an uncut original is prepared over its
        // old media. Either way a failure leaves it playable with a note.
        let preservesReady = again != nil || keepsReady
        showPreparationAdmitted(
            episode.id, queued: queued, again: preservesReady, stagesOriginal: again != nil,
            restoringFullEpisode: restoringFullEpisode
        )
        if queued {
            preparationQueue.enter(WiltedMacWaitingPreparation(
                id: episode.id, title: episode.title, source: episode.feedTitle
            ))
        }
        // A retry replaces the old terminal row immediately. Queued retries
        // are represented by preparationQueue; once one owns the gate it
        // gets the active projection below.
        processorRuns.removeAll { $0.isPodcast && $0.itemID == episode.id }
        preparationFailureCauses[episode.id] = nil
        if !queued { startProjectedProcessorRun(for: episode) }
        podcastOperationMessage = queued
            ? "\(episode.title) is queued behind the preparation in flight."
            : "Preparing \(episode.title)…"
        // The row says only that the episode is preparing; the Larder reads the
        // pipeline's journal back as the narrative and the full log. The request
        // sequence was issued when the reader asked, so the gate can order this
        // run against requests that have not finished downloading yet.
        // Encoded once here, at admission, and stored verbatim: the ticket
        // keeps these exact bytes. Where it transcribes is not fixed here; the
        // run resolves the transcription fields from the current setting when
        // it starts (`runPolicy(resolving:settings:)`).
        let queuedAt = Date()
        // This run owns the row now; an old Google failure must not cover it after a reload.
        clearCloudPrepareRowState(for: episode.id)
        let admittedPolicyData: Data?
        if automaticOffPeak, let offPeakDispatch {
            admittedPolicyData = offPeakDispatch.policySnapshotData
        } else {
            admittedPolicyData = try? JSONEncoder().encode(policySnapshot)
        }
        // A nil policy is an explicit override for Prepare everything downloaded.
        // Do not turn it into a Manual ticket that cannot resume after a deferral.
        let admittedProcessingData = processingPolicy.flatMap { try? JSONEncoder().encode($0) }
        // The place at the gate is taken in the same synchronous step as the
        // sequence, so two requests made together keep their click order. The
        // run records `.pending` (sequence and frozen policy), waits for the
        // slot, and only then records `.running`.
        let admission = reservePreparationAdmission(for: episode.id)
        let requestSequence = admission.sequence
        podcastPreparationTasks[episode.id] = Task { [weak self] in
            defer {
                self?.podcastPreparationTasks[episode.id] = nil
                self?.cloudPreparationEpisodes.remove(episode.id)
                // Every way out of this run leaves the line, including the
                // ones that never reached the admission below.
                if self?.deferredAutomaticPreparations.contains(where: { $0.episodeID == episode.id }) != true {
                    self?.preparationQueue.leave(episode.id)
                }
                self?.finishProjectedProcessorRun(for: episode.id)
                // A run waiting for other Cloud jobs to settle keeps its waiting row and Stop.
                if self?.isWaitingForCloudLimitSettlement(episode.id) != true {
                    self?.finishPrepareAgainRow(episode.id)
                }
            }
            guard let gate = self?.preparationGate else { return }
            guard self?.isClosingTemporaryState == false else {
                gate.discard(admission.reservation)
                await windowRecord.finish(.abandoned, reason: "closing", finishedAt: Date())
                return
            }
            // A sealed request is already durable. Requeueing it here could
            // erase a saved deferral or overwrite its original policy.
            if !automaticOffPeak, await self?.recordQueuedPreparation(
                kind: .podcastPreparation, subjectID: episode.id, sequence: requestSequence,
                policySnapshot: admittedPolicyData, processingPolicy: admittedProcessingData
            ) != true {
                // Not durably queued: give the place in line back and do not run.
                gate.discard(admission.reservation)
                if self?.isWithdrawnDeferredPreparation(episode.id, sequence: requestSequence) == true {
                    await windowRecord.finish(.skipped, reason: "withdrawn", finishedAt: Date())
                    return
                }
                // No durable ticket exists to terminalize, so this only marks the
                // request for reconciliation, as the running-acknowledgement
                // failure below does.
                await self?.recordWorkTicketTransition(kind: .podcastPreparation, subjectID: episode.id,
                    requestSequence: requestSequence, state: .failed, requiresAttempt: true)
                self?.markPreparationNotStarted(episode, again: preservesReady)
                await windowRecord.finish(.failed, reason: "request-not-saved", finishedAt: Date())
                return
            }
            self?.clearPreparationPreference(for: episode.id, through: requestSequence)
            do {
                try await gate.admit(admission.reservation)
            } catch {
                if self?.isWithdrawnDeferredPreparation(episode.id, sequence: requestSequence) == true {
                    await windowRecord.finish(.skipped, reason: "withdrawn", finishedAt: Date())
                    return
                }
                self?.markPreparationCancelled(episode.id, again: preservesReady)
                await self?.recordWorkTicketTransition(
                    kind: .podcastPreparation, subjectID: episode.id,
                    requestSequence: requestSequence, state: .cancelled
                )
                await windowRecord.finish(.abandoned, reason: "cancelled", finishedAt: Date())
                return
            }
            defer { gate.release() }
            guard self?.isClosingTemporaryState == false else {
                await windowRecord.finish(.abandoned, reason: "closing", finishedAt: Date())
                return
            }
            if self?.isWithdrawnDeferredPreparation(episode.id, sequence: requestSequence) == true {
                await windowRecord.finish(.skipped, reason: "withdrawn", finishedAt: Date())
                return
            }
            var dispatchDate = Date()
            if automaticOffPeak, let self, let effectiveProcessingPolicy,
               let offPeakDispatch, let store = self.store {
                _ = await self.automaticWorkIsHeldFresh(episode.id)
                let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episode.id)
                guard !self.isWithdrawnDeferredPreparation(episode.id, sequence: requestSequence) else {
                    await windowRecord.finish(.skipped, reason: "withdrawn", finishedAt: Date())
                    return
                }
                guard let ticket else {
                    self.markPreparationNotStarted(episode, again: false)
                    await windowRecord.finish(.failed, reason: "ticket-unavailable", finishedAt: Date())
                    return
                }
                guard ticket.requestSequence == requestSequence,
                      ticket.state == .pending || ticket.state == .deferred else {
                    await windowRecord.finish(.skipped, reason: "superseded", finishedAt: Date())
                    return
                }
                let hold = self.automaticWorkGate(episode.id)
                if Self.loadAutomationSettings(from: self.preferences).transcriptionModel.isCloud,
                   !policySnapshot.isCloudLimitTakeover {
                    await windowRecord.finish(.skipped, reason: "cloud-local-only", finishedAt: Date())
                    return
                }
                if Task.isCancelled || hold == .held || !self.canDispatchScheduledPreparation(episode.id) {
                    self.markPreparationCancelled(episode.id, again: false)
                    await self.recordWorkTicketTransition(kind: .podcastPreparation, subjectID: episode.id,
                        requestSequence: requestSequence, state: .cancelled)
                    await windowRecord.finish(Task.isCancelled ? .abandoned : .skipped, reason: "not-dispatched", finishedAt: Date())
                    return
                }
                dispatchDate = offPeakDispatch.now()
                if hold == .unknown || ticket.nextEligibleAt.map({ dispatchDate < $0.date }) == true
                    || WiltedAutomationCoordinator.preparationPlan(
                        processingPolicy: effectiveProcessingPolicy, at: dispatchDate
                    ) != .prepareNow
                    || !self.offPeakMemberIsCurrent(
                        offPeakDispatch, subjectID: episode.id,
                        processingPolicy: effectiveProcessingPolicy, at: dispatchDate
                    ) {
                    self.parkAdmittedPreparation(episode, ticket: ticket, processing: effectiveProcessingPolicy,
                                                 snapshot: policySnapshot)
                    await windowRecord.finish(.skipped, reason: "deferred", finishedAt: Date())
                    return
                }
            } else if let self, let effectiveProcessingPolicy, effectiveProcessingPolicy.isOffPeak,
                      !automaticOffPeak {
                dispatchDate = scheduledAt.map { $0.addingTimeInterval(Date().timeIntervalSince(queuedAt)) } ?? Date()
                if WiltedAutomationCoordinator.preparationPlan(
                    processingPolicy: effectiveProcessingPolicy, at: dispatchDate
                ) != .prepareNow {
                    await windowRecord.finish(.skipped, reason: "outside-window", finishedAt: Date())
                    return
                }
            }
            // A Cloud run holds the cross-process job lock from here to its conclusion.
            var cloudJobLock: WiltedCloudJobLock?
            defer { cloudJobLock?.release() }
            if let self {
                let start = await self.lockForCloudRun(
                    episode, requestSequence: requestSequence, processing: effectiveProcessingPolicy ?? .manual,
                    snapshot: policySnapshot, preservesReady: preservesReady, windowRecord: windowRecord)
                guard start.proceed else { return }
                cloudJobLock = start.lock
            }
            self?.preparationQueue.leave(episode.id)
            self?.startProjectedProcessorRun(for: episode)
            if queued {
                self?.showPreparationStarted(
                    episode, again: preservesReady, stagesOriginal: again != nil,
                    restoringFullEpisode: restoringFullEpisode
                )
            }
            // The one write that spends an attempt: this run owns the slot now.
            let acknowledgedTicket = await self?.recordRunningPreparation(
                kind: .podcastPreparation, subjectID: episode.id, sequence: requestSequence,
                policySnapshot: admittedPolicyData,
                admitting: true, at: dispatchDate,
                offPeakDispatch: automaticOffPeak ? offPeakDispatch : nil
            )
            if self?.isWithdrawnDeferredPreparation(episode.id, sequence: requestSequence) == true {
                await windowRecord.finish(.skipped, reason: "withdrawn", finishedAt: Date())
                return
            }
            // Capture only the actual returned persisted running generation;
            // a missing acknowledgement stops admission before pipeline work.
            let attempt = acknowledgedTicket.flatMap { ticket -> PreparationAttemptIdentity? in
                guard ticket.state == .running, ticket.requestSequence == requestSequence else { return nil }
                return try? PreparationAttemptIdentity(
                    requestSequence: ticket.requestSequence, attemptCount: ticket.attemptCount
                )
            }
            guard let attempt else {
                if automaticOffPeak, let store = self?.store,
                   let current = try? await store.workTicket(kind: .podcastPreparation, subjectID: episode.id),
                   current.requestSequence == requestSequence,
                   (current.state == .pending || current.state == .deferred) {
                    self?.parkAdmittedPreparation(
                        episode, ticket: current,
                        processing: effectiveProcessingPolicy ?? .manual,
                        snapshot: policySnapshot
                    )
                    await windowRecord.finish(.skipped, reason: "deferred", finishedAt: Date())
                    return
                }
                if automaticOffPeak {
                    self?.markPreparationNotStarted(episode, again: preservesReady)
                    await windowRecord.finish(.failed, reason: "not-admitted", finishedAt: Date())
                    return
                }
                // No pipeline work may start without the exact persisted running
                // acknowledgement. Preserve the ticket for reconciliation and
                // leave a truthful local retry state instead of completing work
                // behind an unacknowledged durable running claim.
                //
                // The ticket was saved `.pending` and the running write was not
                // acknowledged, so it is closed here by its own sequence as a
                // retryable failure. Left pending, startup recovery would start
                // work for a request this run reported as failed. A newer
                // sequence on the row makes this write a no-op.
                await self?.recordWorkTicketTransition(
                    kind: .podcastPreparation, subjectID: episode.id,
                    requestSequence: requestSequence, state: .failed,
                    failureKind: PodcastDownloadFailureKind.retryable.rawValue,
                    lastFailureMessage: Self.articlePreparationNotSavedDetail
                )
                self?.markPreparationNotStarted(episode, again: preservesReady)
                await windowRecord.finish(.failed, reason: "not-admitted", finishedAt: Date())
                return
            }
            let foregroundHistory: (WiltedBackgroundSession, WiltedBackgroundHistory.Event)?
            if let self, automaticOffPeak, again == nil {
                let session = WiltedBackgroundSession.foreground(
                    directory: self.libraryURL.deletingLastPathComponent()
                )
                let event = WiltedBackgroundHistory.Event(
                    kind: .episode, title: episode.title, startedAt: Date(), outcome: .running, afterQuit: false
                )
                // Foreground automatic work shares the history but never owns
                // the helper's active-run marker or handoff status.
                try? session.history.record(event)
                foregroundHistory = (session, event)
            } else {
                foregroundHistory = nil
            }
            let admittedRunPolicy = acknowledgedTicket?.policySnapshot.flatMap {
                try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: $0)
            } ?? policySnapshot
            let runStartedAt = Date()
            var cloudReport: WiltedCloudExecutionReport?
            // Where this run transcribes, read from the setting now that it
            // owns the slot; nil until resolved.
            var resolvedRunPolicy: PodcastPreparationPolicySnapshot?
            // Written with the terminal outcome only for a run that started:
            // local once resolved local, cloud only after admission succeeds.
            var runLocation: WiltedWindowRecord.Location?
            do {
                guard let self else {
                    Self.recordForegroundAutomaticOutcome(foregroundHistory, .interrupted, reason: .interrupted)
                    await windowRecord.finish(.abandoned, startedAt: runStartedAt, reason: "released", finishedAt: Date())
                    return
                }
                let takeoverModel = admittedRunPolicy.isCloudLimitTakeover
                    ? await self.resolveLocalTakeoverModel() : nil
                var runPolicySnapshot = try self.runPolicy(
                    resolving: admittedRunPolicy, settings: self.automationSettings,
                    localTakeoverModel: takeoverModel)
                resolvedRunPolicy = runPolicySnapshot
                // An episode too long for Google runs here without any limit being reached.
                if runPolicySnapshot.isCloudLimitTakeover, runPolicySnapshot.keptRoute != .thisMac {
                    self.showCloudLimitTakeoverStatus(for: episode, preservesReady: preservesReady)
                }
                try Task.checkCancellation()
                // Registered before admission with no suspension between: Quit cancels it or admission refuses it.
                if runPolicySnapshot.transcriptionModel == .cloud { self.cloudPreparationEpisodes.insert(episode.id) }
                let cloudReservation: WiltedCloudSpendReservation?
                switch try await self.admitOrHandleForegroundCloudSpend(
                    policy: runPolicySnapshot, admittedPolicy: admittedRunPolicy,
                    admittedPolicyData: admittedPolicyData, admittedProcessingData: admittedProcessingData,
                    processingPolicy: effectiveProcessingPolicy, episode: episode, again: again,
                    keepsReady: keepsReady, automatic: automatic, scheduledAt: scheduledAt,
                    cloudJobLock: &cloudJobLock, windowRecord: windowRecord) {
                case let .proceed(finalPolicy, reservation, location):
                    runPolicySnapshot = finalPolicy; resolvedRunPolicy = finalPolicy
                    cloudReservation = reservation; runLocation = location
                case .parked:
                    Self.recordForegroundAutomaticOutcome(foregroundHistory, .waiting, reason: .waitingForRetry)
                    return
                }
                let summary: String
                do {
                    summary = try await self.runPreparation(
                        pipeline: pipeline, itemID: itemID, episode: episode,
                        policy: runPolicySnapshot, attempt: attempt, again: again,
                        replacesReadyAudio: preservesReady,
                        deferStartupInterruption: self.startupInterruptionDeferral(
                            for: episode, scheduled: automaticOffPeak,
                            attempt: attempt, ticket: acknowledgedTicket))
                } catch {
                    cloudReport = await self.concludeCloudSpend(cloudReservation, episode: episode, attempt: attempt)
                    throw error
                }
                cloudReport = await self.concludeCloudSpend(cloudReservation, episode: episode, attempt: attempt)
                await self.finishSuccessfulPreparation(
                    episode: episode, itemID: itemID, summary: summary,
                    requestSequence: requestSequence, attempt: attempt)
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .completed, reason: nil)
                let finishedAt = Date()
                await windowRecord.finish(.prepared, startedAt: runStartedAt, finishedAt: finishedAt, transcriptionSeconds: max(0, finishedAt.timeIntervalSince(runStartedAt)), cloud: cloudReport, location: runLocation)
            } catch is CancellationError {
                self?.finishCancelledPreparationAttempt(episode.id, attempt: attempt, again: preservesReady)
                await self?.recordWorkTicketTransition(
                    kind: .podcastPreparation, subjectID: episode.id,
                    requestSequence: requestSequence, state: .cancelled, expectedAttempt: attempt, requiresAttempt: true
                )
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .stopped, reason: .cancelled)
                // A Cloud run cancelled by Quit says so; the record is written before the app exits.
                let cancelReason = resolvedRunPolicy?.transcriptionModel == .cloud
                    && self?.isQuitInProgress == true ? "quit" : "cancelled"
                await windowRecord.finish(.abandoned, startedAt: runStartedAt, reason: cancelReason, finishedAt: Date(), cloud: cloudReport, location: runLocation)
            } catch let waiting as PodcastPreparationError where waiting.isLabellerWaiting {
                // The store already holds the deferred ticket; a targeted
                // deadline resumes this exact non-Off-peak request.
                await self?.showLabellerWaitingAttempt(episode.id, attempt: attempt)
                await self?.scheduleNonOffPeakPreparationRetry(
                    subjectID: episode.id, requestSequence: requestSequence
                )
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .waiting, reason: .waitingForRetry)
                await windowRecord.finish(.skipped, startedAt: runStartedAt, reason: "waiting-for-retry", finishedAt: Date(), cloud: cloudReport, location: runLocation)
            } catch PodcastPreparationError.workerStartupWaiting {
                // The pipeline has drained its journal and the store has parked this generation.
                await self?.scheduleNonOffPeakPreparationRetry(
                    subjectID: episode.id, requestSequence: requestSequence
                )
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .waiting, reason: .waitingForRetry)
                await windowRecord.finish(.skipped, startedAt: runStartedAt, reason: "startup-waiting", finishedAt: Date(), cloud: cloudReport, location: runLocation)
            } catch PodcastPreparationError.speechServiceWaiting {
                await self?.finishSpeechServiceWait(episode, attempt: attempt, policySnapshot: policySnapshot, processing: effectiveProcessingPolicy, preservesReady: preservesReady)
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .waiting, reason: .waitingForRetry)
                await windowRecord.finish(.skipped, startedAt: runStartedAt, reason: "speech-service-waiting", finishedAt: Date(), cloud: cloudReport, location: runLocation)
            } catch {
                // The row shows a short cause beside Retry; the log that led
                // to it stays with the run.
                let startupFailure = (error as? PodcastPreparationError) == .workerStartupInterrupted
                let failedAt = Date()
                await windowRecord.finish(.failed, startedAt: runStartedAt, reason: startupFailure ? "workerStartupInterrupted" : Self.windowFailureReason(for: error), finishedAt: failedAt, transcriptionSeconds: max(0, failedAt.timeIntervalSince(runStartedAt)), cloud: cloudReport, location: runLocation)
                if !startupFailure {
                    self?.finishFailedPreparationAttempt(episode, attempt: attempt, error: error, again: preservesReady)
                }
                // `PreparationCoordinator` classifies every terminal failure
                // into a `ProducerError` with its own `retryable` flag before
                // it ever reaches here; anything else reaching this catch
                // (a decode fault, a thrown non-`ProducerError`) has no
                // classification to trust and is conservatively terminal.
                let failureKind: PodcastDownloadFailureKind =
                    (error as? ProducerError)?.retryable == true ? .retryable : .terminal
                let failed = await self?.recordWorkTicketTransition(
                    kind: .podcastPreparation, subjectID: episode.id,
                    requestSequence: requestSequence, state: .failed,
                    failureKind: failureKind.rawValue, lastFailureMessage: LogSafeError.describe(error), expectedAttempt: attempt, requiresAttempt: true
                )
                if startupFailure, let self {
                    if failed == nil, let store = self.store,
                       let current = try? await store.workTicket(kind: .podcastPreparation, subjectID: episode.id),
                       (current.requestSequence != requestSequence || current.attemptCount != attempt.attemptCount
                            || current.state == .cancelled || current.state == .deferred) {
                        Self.recordForegroundAutomaticOutcome(
                            foregroundHistory, .interrupted, reason: .interrupted
                        )
                        return
                    }
                    self.finishFailedPreparationAttempt(episode, attempt: attempt, error: error, again: preservesReady)
                }
                Self.recordForegroundAutomaticOutcome(
                    foregroundHistory,
                    startupFailure ? .interrupted : .failed,
                    reason: startupFailure ? .interrupted : .processingFailed
                )
            }
        }
        return true
#else
        return false
#endif
    }
}
