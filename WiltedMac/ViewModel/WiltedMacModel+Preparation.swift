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

    /// Records one state transition for a work ticket, find-or-inserting it
    /// first if this is its first write.
    ///
    /// The actual find/validate/mutate/save happens in a single call to
    /// `LocalLibraryStore.applyWorkTicketTransition` -- one actor hop, no
    /// `await` in the middle -- because that is what serializes two
    /// concurrent transitions for the same subject. This method is called
    /// from detached `Task`s at nine call sites (register/consume/withdraw,
    /// download, article and podcast preparation), and Swift gives no
    /// ordering guarantee between those Tasks: a `.running` written by one
    /// can race a `.pending` written by another for the same subject. Doing
    /// the whole transition inside one actor-isolated store call, rather than
    /// composing `issueWorkTicket` + local mutation + `upsertWorkTicket`
    /// across two awaits, is what closes that window -- the actor itself
    /// orders the two calls, whichever arrives second simply sees the first
    /// one's result already applied.
    ///
    /// Errors are never swallowed. An illegal transition (a terminal ticket
    /// dragged back open) and any store-level failure are both logged at
    /// `.warning` with the subject and the attempted state; a lost or
    /// rejected ticket write has to be observable somewhere, given the
    /// store's own measured behavior that a conflicting unique-constraint
    /// insert already throws on neither side.
    @discardableResult
    func recordWorkTicketTransition(
        kind: WorkTicketKind,
        subjectID: String,
        requestSequence: Int? = nil,
        state: WorkTicketState,
        resolvedItemID: String? = nil,
        policySnapshot: Data? = nil,
        processingPolicy: Data? = nil,
        failureKind: String? = nil,
        lastFailureMessage: String? = nil,
        admitting: Bool = false,
        at date: Date = Date(),
        expectedAttempt: PreparationAttemptIdentity? = nil,
        requiresAttempt: Bool = false,
        offPeakDispatch: WiltedOffPeakDispatchContext? = nil
    ) async -> WorkTicket? {
        if kind == .podcastPreparation, let requestSequence,
           isWithdrawnDeferredPreparation(subjectID, sequence: requestSequence) { return nil }
        if requiresAttempt && expectedAttempt == nil {
            Self.workTicketLog.warning(
                "terminal ticket write skipped: \(self.episodeLogContext(subjectID, requestSequence: requestSequence), privacy: .public) state=\(state.rawValue, privacy: .public) reconciliationRequired=true; no acknowledged generation"
            )
            if kind == .podcastPreparation,
               let requestSequence,
               preparationPublicationRequests[subjectID]?.attempt == nil,
               (preparationPublicationRequests[subjectID]?.requestSequence ?? requestSequence) == requestSequence {
                var request = preparationPublicationRequests[subjectID]
                    ?? WiltedMacPreparationPublication.Request(requestSequence: requestSequence)
                request.acknowledged = false
                request.needsReconciliation = true
                preparationPublicationRequests[subjectID] = request
                podcastOperationMessage = "Preparation state is out of date. Restart Wilted, then retry."
                librarySyncController?.requestPublish()
            }
            return nil
        }
        var publicationOperation: UUID?
        if kind == .podcastPreparation {
            let current = preparationPublicationRequests[subjectID]
            let old = current?.requestSequence ?? -1
            if let expectedAttempt {
                // A stale terminal cannot clear or acknowledge a newer local generation.
                if current?.attempt == expectedAttempt { publicationOperation = current?.operationID }
            } else if requestSequence == nil || requestSequence! > old || current == nil
                        || (state == .running && admitting) {
                if requestSequence == nil || requestSequence! >= old {
                    let request = WiltedMacPreparationPublication.Request(
                        requestSequence: requestSequence, withdrawn: requestSequence == nil && state == .cancelled)
                    preparationPublicationRequests[subjectID] = request
                    publicationOperation = request.operationID
                    librarySyncController?.requestPublish()
                }
            } else {
                publicationOperation = current?.operationID
            }
        }
        guard let store else { return nil }
        let now = Timestamp(date)
        do {
            let ticket: WorkTicket?
            if let dispatch = offPeakDispatch {
                guard kind == .podcastPreparation, state == .running,
                      subjectID == dispatch.member.episodeID, requestSequence == dispatch.member.requestSequence
                else { return nil }
                ticket = try await store.beginOffPeakPodcastPreparation(
                    subjectID: subjectID, requestSequence: dispatch.member.requestSequence,
                    expectedAttemptCount: dispatch.member.attemptCount + 1, opening: dispatch.opening,
                    contentHash: dispatch.member.contentHash, policySnapshot: dispatch.policySnapshotData,
                    processingPolicy: dispatch.processingPolicyData, admittedAt: dispatch.admittedAt,
                    foreground: true, at: now
                )
            } else if let expectedAttempt, kind == .podcastPreparation {
                ticket = try await store.finishPreparationAttempt(subjectID: subjectID, attempt: expectedAttempt,
                    state: state, failureKind: failureKind, lastFailureMessage: lastFailureMessage, at: now)
            } else if admitting, let requestSequence {
                ticket = try await store.readmitWorkTicket(
                    kind: kind, subjectID: subjectID, requestSequence: requestSequence,
                    resolvedItemID: resolvedItemID, policySnapshot: policySnapshot,
                    processingPolicy: processingPolicy, failureKind: failureKind, to: state, at: now
                )
            } else {
                ticket = try await store.applyWorkTicketTransition(
                    kind: kind, subjectID: subjectID, requestSequence: requestSequence,
                    resolvedItemID: resolvedItemID, policySnapshot: policySnapshot,
                    processingPolicy: processingPolicy, to: state,
                    failureKind: failureKind, lastFailureMessage: lastFailureMessage, at: now
                )
            }
            if kind == .podcastPreparation, let ticket, let publicationOperation,
               let current = preparationPublicationRequests[subjectID] {
                preparationPublicationRequests[subjectID] = current.acknowledging(ticket, operationID: publicationOperation)
            }
            librarySyncController?.requestPublish()
            return ticket
        } catch {
            Self.workTicketLog.warning(
                "work ticket transition failed: kind=\(kind.rawValue, privacy: .public) \(self.episodeLogContext(subjectID, requestSequence: requestSequence ?? expectedAttempt?.requestSequence, attempt: expectedAttempt?.attemptCount), privacy: .public) attemptedState=\(state.rawValue, privacy: .public) error=\(LogSafeError.describe(error), privacy: .public)"
            )
            return nil
        }
    }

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
        // Whether this run waits is decided now, so the row can say so now,
        // and so the Larder can list it in the order it will run. The place in
        // line is taken here rather than where the run suspends on the gate:
        // those are one main-actor hop apart, and a row saying `Queued` that
        // the Larder cannot name is the gap this closes.
        //
        // The gate is asked, and so is this process: a run becomes the gate's
        // business only when its task body reaches `admit()`, one main-actor
        // hop after it was started, so two downloads landing together could
        // both find the gate free and both claim to be preparing. A task
        // already in the table is a run that precedes this one -- this episode
        // cannot be in it, the guard above refused that -- and if that run
        // turns out to be leaving, this one is admitted immediately and the
        // row is corrected below rather than left waiting.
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
        // The row says only that the episode is preparing. Every status the
        // worker emits is journalled by the pipeline, and the Larder reads that
        // journal back as the narrative and, on request, the full log.
        //
        // The request sequence was issued when the reader asked for the
        // episode, so the gate can order this run against requests that have
        // not finished downloading yet.
        // Encoded once here, at admission, and never re-derived: the ticket
        // this becomes carries this exact snapshot verbatim through to run
        // start, even if `automationSettings` changes while the run sits
        // queued behind another one on the gate.
        let queuedAt = Date()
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
                // Every way out of this run leaves the line, including the
                // ones that never reached the admission below.
                if self?.deferredAutomaticPreparations.contains(where: { $0.episodeID == episode.id }) != true {
                    self?.preparationQueue.leave(episode.id)
                }
                self?.finishProjectedProcessorRun(for: episode.id)
                self?.finishPrepareAgainRow(episode.id)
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
            let runPolicySnapshot = acknowledgedTicket?.policySnapshot.flatMap {
                try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: $0)
            } ?? policySnapshot
            let runStartedAt = Date()
            do {
                guard let self else {
                    Self.recordForegroundAutomaticOutcome(foregroundHistory, .interrupted, reason: .interrupted)
                    await windowRecord.finish(.abandoned, startedAt: runStartedAt, reason: "released", finishedAt: Date())
                    return
                }
                try Task.checkCancellation()
                let summary = try await self.runPreparation(
                    pipeline: pipeline, itemID: itemID, episode: episode,
                    policy: runPolicySnapshot, attempt: attempt, again: again,
                    replacesReadyAudio: preservesReady,
                    deferStartupInterruption: self.startupInterruptionDeferral(
                        for: episode, scheduled: automaticOffPeak,
                        attempt: attempt, ticket: acknowledgedTicket))
                await self.finishSuccessfulPreparation(
                    episode: episode, itemID: itemID, summary: summary,
                    requestSequence: requestSequence, attempt: attempt)
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .completed, reason: nil)
                let finishedAt = Date()
                await windowRecord.finish(.prepared, startedAt: runStartedAt, finishedAt: finishedAt, transcriptionSeconds: max(0, finishedAt.timeIntervalSince(runStartedAt)))
            } catch is CancellationError {
                self?.finishCancelledPreparationAttempt(episode.id, attempt: attempt, again: preservesReady)
                await self?.recordWorkTicketTransition(
                    kind: .podcastPreparation, subjectID: episode.id,
                    requestSequence: requestSequence, state: .cancelled, expectedAttempt: attempt, requiresAttempt: true
                )
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .stopped, reason: .cancelled)
                await windowRecord.finish(.abandoned, startedAt: runStartedAt, reason: "cancelled", finishedAt: Date())
            } catch let waiting as PodcastPreparationError where waiting.isLabellerWaiting {
                // The store already holds the deferred ticket; a targeted
                // deadline resumes this exact non-Off-peak request.
                await self?.showLabellerWaitingAttempt(episode.id, attempt: attempt)
                await self?.scheduleNonOffPeakPreparationRetry(
                    subjectID: episode.id, requestSequence: requestSequence
                )
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .waiting, reason: .waitingForRetry)
                await windowRecord.finish(.skipped, startedAt: runStartedAt, reason: "waiting-for-retry", finishedAt: Date())
            } catch PodcastPreparationError.workerStartupWaiting {
                // The pipeline has drained its journal and the store has parked this generation.
                await self?.scheduleNonOffPeakPreparationRetry(
                    subjectID: episode.id, requestSequence: requestSequence
                )
                Self.recordForegroundAutomaticOutcome(foregroundHistory, .waiting, reason: .waitingForRetry)
                await windowRecord.finish(.skipped, startedAt: runStartedAt, reason: "startup-waiting", finishedAt: Date())
            } catch {
                // The row shows a short cause beside Retry; the log that led
                // to it stays with the run.
                let startupFailure = (error as? PodcastPreparationError) == .workerStartupInterrupted
                let failedAt = Date()
                await windowRecord.finish(.failed, startedAt: runStartedAt, reason: startupFailure ? "workerStartupInterrupted" : Self.windowFailureReason(for: error), finishedAt: failedAt, transcriptionSeconds: max(0, failedAt.timeIntervalSince(runStartedAt)))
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

#if canImport(WiltedProducer)
    private static func recordForegroundAutomaticOutcome(
        _ context: (WiltedBackgroundSession, WiltedBackgroundHistory.Event)?,
        _ outcome: WiltedBackgroundHistory.Outcome,
        reason: WiltedBackgroundHistory.Reason?
    ) {
        guard let (session, event) = context else { return }
        try? session.history.record(WiltedBackgroundHistory.Event(
            id: event.id, kind: event.kind, title: event.title, startedAt: event.startedAt,
            finishedAt: Date(), outcome: outcome, reason: reason, afterQuit: false
        ))
    }

    /// Publishes the active run before the preparation actor has written its
    /// first journal entry. Queued work remains in preparationQueue until it
    /// owns the gate, so the two Processor sections cannot show duplicate rows.
    private func startProjectedProcessorRun(for episode: WiltedMacEpisode) {
        let run = WiltedMacProcessorRun(
            id: Self.podcastRequestPrefix + episode.id,
            itemID: episode.id,
            isPodcast: true,
            title: episode.title,
            source: episode.feedTitle,
            stage: "preparing",
            detail: Self.preparingStage,
            narrative: Self.preparingStage,
            fraction: nil,
            outcome: .running,
            updatedAt: Date()
        )
        projectedProcessorRuns[episode.id] = run
        processorRuns.removeAll { $0.isPodcast && $0.itemID == episode.id }
        processorRuns.insert(run, at: 0)
    }

    /// Drops the local projection once the task has left the process-owned
    /// table. The next journal refresh then supplies the durable terminal row,
    /// if one exists.
    private func finishProjectedProcessorRun(for episodeID: String) {
        let projected = projectedProcessorRuns.removeValue(forKey: episodeID)
        if let projected, let index = processorRuns.firstIndex(of: projected) {
            processorRuns.remove(at: index)
        }
        refreshProcessorRuns()
    }
#endif

    /// What a row says when its preparation failed. The Larder row shows the
    /// short cause from its typed phase beside the Retry control.
    nonisolated static let preparationFailedLabel = "Preparation failed. Retry it from Larder."

#if canImport(WiltedProducer)
    /// The short cause a failed row shows beside Retry, chosen from the error's
    /// typed code. The error's own message never reaches the row.
    nonisolated static func preparationFailureCause(for error: any Error) -> String {
        if (error as? PodcastPreparationError) == .workerStartupInterrupted {
            return "Preparation worker could not start"
        }
        if let guidance = cohereFailureGuidance(for: error) { return guidance }
        guard let code = (error as? ProducerError)?.code else { return "Preparation failed" }
        switch code {
        case .timedOut: return "Timed out"
        case .speechUnavailable: return "Speech unavailable"
        case .extractionFailed: return "Could not read the source"
        case .outputInvalid: return "Output was unusable"
        case .protocolMismatch: return "Worker needs an update"
        case .invalidRequest, .unsupported: return "Not supported"
        case .cancelled: return "Cancelled"
        case .failed: return "Preparation failed"
        }
    }
    /// The bounded, typed cause stored with a failed window episode. No raw
    /// error message or path reaches the window record.
    nonisolated static func windowFailureReason(for error: any Error) -> String {
        if let prep = error as? PodcastPreparationError {
            switch prep {
            case .episodeNotDownloaded: return "episodeNotDownloaded"
            case .workerUnavailable: return "workerUnavailable"
            case .workerFailed(let code, _): return "workerFailed:\(code)"
            case .workerStartupInterrupted: return "workerStartupInterrupted"
            case .workerStartupWaiting: return "workerStartupWaiting"
            case .workerTimedOut: return "workerTimedOut"
            case .malformedWorkerResponse: return "malformedWorkerResponse"
            case .preparedAudioUnreadable: return "preparedAudioUnreadable"
            case .readyAudioChanged: return "readyAudioChanged"
            case .cancelled: return "cancelled"
            case .labellerWaiting(_, let kind): return "labellerWaiting:\(kind)"
            }
        }
        if let code = (error as? ProducerError)?.code { return code.rawValue }
        return "preparationFailed"
    }
#endif

    /// What a row says once its preparation owns the single run slot.
    nonisolated static let preparingStage = "Preparing…"

    /// What a row says while it waits for the run ahead of it to finish. The
    /// GPU admits one preparation, so the rest queue instead of failing.
    nonisolated static let preparationQueuedStage = "Queued"

    /// The article composer's equivalent of `preparationQueuedStage`. An
    /// article has one detail line rather than a row stage, so it says the
    /// whole sentence.
    nonisolated static let articlePreparationQueuedDetail = "Queued behind the preparation in flight."

    /// Runs a podcast preparation again from its Larder row. The Retry control
    /// lives next to the failure it retries.
    func retryProcessorRun(_ run: WiltedMacProcessorRun) {
        guard run.isPodcast else { return }
        guard let episode = episodes.first(where: { $0.id == run.itemID }) else {
            // The restore control lives on Feeds, so the sentence has to name
            // the surface the reader can actually press.
            processorOperationMessage = dismissedEpisodes.contains(where: { $0.id == run.itemID })
                ? "Restore \(run.title) from Feeds before retrying preparation."
                : "\(run.title) is no longer in Feeds. Add it again before retrying preparation."
            return
        }
        processorOperationMessage = nil
        prepareEpisode(episode)
    }

    func cancelEpisodePreparation(_ episode: WiltedMacEpisode) {
        if cancelDeferredPreparation(episode.id) { return }
        podcastPreparationTasks[episode.id]?.cancel()
    }

    /// Stops a run that is still waiting for the slot, from Larder, where the
    /// waiting run is named but its episode row is not in reach. The gate lets
    /// a queued caller leave at the moment it is cancelled rather than when
    /// the run ahead of it finishes, so the row clears now.
    func cancelWaitingPreparation(_ waiting: WiltedMacWaitingPreparation) {
        if cancelDeferredPreparation(waiting.id) { return }
        podcastPreparationTasks[waiting.id]?.cancel()
    }

    private func cancelDeferredPreparation(_ episodeID: String) -> Bool {
        guard let job = deferredAutomaticPreparations.first(where: { $0.episodeID == episodeID }) else { return false }
#if canImport(WiltedProducer)
        if let sequence = job.requestSequence {
            // Record the withdrawal before removing its admission preference.
            setDeferredPreparationWithdrawal(episodeID, sequence: sequence, pending: true)
            clearWithdrawnPreparationPreference(episodeID, sequence: sequence)
            let reservedSequence = preparationRequestSequences[episodeID]
            let publishedSequence = preparationPublicationRequests[episodeID]?.requestSequence
            let superseded = (reservedSequence ?? sequence) > sequence || (publishedSequence ?? sequence) > sequence
            removeDeferredAutomaticPreparation(episodeID, leaveQueue: !superseded, preservePreference: true)
            if !superseded {
                podcastPreparationTasks[episodeID]?.cancel()
                if reservedSequence == sequence { preparationRequestSequences[episodeID] = nil }
                preparationPublicationRequests[episodeID] = .init(requestSequence: sequence, withdrawn: true)
                librarySyncController?.requestPublish()
                updateEpisode(episodeID) { $0.preparationState = .notPrepared }
                podcastOperationMessage = "Preparation cancelled."
            }
            if let store {
                Task { [weak self] in
                    await self?.acknowledgeDeferredPreparationWithdrawal(episodeID, sequence: sequence, in: store)
                }
            }
            return true
        }
#endif
        podcastPreparationTasks[episodeID]?.cancel()
        removeDeferredAutomaticPreparation(episodeID)
#if canImport(WiltedProducer)
        withdrawPreparationRequest(for: episodeID)
#endif
        updateEpisode(episodeID) { $0.preparationState = .notPrepared }
        podcastOperationMessage = "Preparation cancelled."
        return true
    }

#if canImport(WiltedProducer)
    /// Starts whatever the Larder has next, once the episode that was playing
    /// has been finished by hand.
    ///
    /// Playing an episode to its end advances inside the controller's own
    /// completion sequence. Saying "I am done with this" at 91% means the same
    /// thing to a listener, and it was stopping the audio instead: the two ways
    /// of finishing an episode agreed about the durable record and disagreed
    /// about what happened next. `retireFinishedEpisode` has already taken the
    /// finished episode off the queue, so the next one is normally its head --
    /// asking the controller for "next" would be asking relative to an item
    /// that is no longer in the list.
    ///
    /// "Normally" is doing real work there, which is why the head is not
    /// trusted blindly. `retireFinishedEpisode` swallows a failed
    /// `removePodcastQueueEpisode`, and `refreshPodcastQueueState` returns
    /// early when the store cannot be read, so either fault leaves the episode
    /// that was just finished sitting at the head of the queue. Starting it
    /// again is the worst possible answer to "I am done with this", so the
    /// episode just retired is skipped explicitly rather than assumed gone.
    func advanceToNextLarderEpisode() {
        guard isPodcastPlayback else {
            Self.playbackLog.notice("advanceToNextLarderEpisode: not podcast playback")
            return
        }
        guard let next = nextLarderEpisodeToPlay() else {
            Self.playbackLog.notice("advanceToNextLarderEpisode: no next episode")
            return
        }
        Self.playbackLog.notice(
            "advanceToNextLarderEpisode: next \(self.episodeLogContext(next.id), privacy: .public)"
        )
        playEpisode(next)
    }

#endif
}
