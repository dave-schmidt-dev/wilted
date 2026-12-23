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

#if canImport(WiltedProducer)
    static func recordForegroundAutomaticOutcome(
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
    func startProjectedProcessorRun(for episode: WiltedMacEpisode) {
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
    func finishProjectedProcessorRun(for episodeID: String) {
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
        if error is WiltedCloudNotSetUp { return WiltedCloudNotSetUp.reason }
        if error is WiltedCloudRetryBlocked { return WiltedCloudRetryBlocked.cause }
        if let refusal = error as? WiltedCloudSpendRefusal {
            switch refusal.kind {
            case .limitReached: return "Cloud spending limit reached"
            case .limitBusy: return "Waiting for another Cloud job to settle"
            case .imageChanged: return "Cloud image changed"
            case .ledgerUnavailable: return "Cloud spending could not be checked"
            case .overFourHours: return "Longer than the Cloud limit"
            }
        }
        if let guidance = cohereFailureGuidance(for: error) { return guidance }
        if let cause = speechServiceFailureCause(for: error) { return cause }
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

    /// Fixed wording for the worker's speech-service failure codes. The
    /// worker's own message never reaches the row.
    nonisolated static func speechServiceFailureCause(for error: any Error) -> String? {
        guard case let PodcastPreparationError.workerFailed(code, _) = error else { return nil }
        switch code {
        case "speech-episode-fault": return "The speech model fails on this episode's audio"
        case "speech-service-unavailable", PodcastPreparationError.speechServiceWaitingCode:
            return "The speech service did not recover within 30 minutes"
        default: return nil
        }
    }

    /// The bounded, typed cause stored with a failed window episode. No raw
    /// error message or path reaches the window record.
    nonisolated static func windowFailureReason(for error: any Error) -> String {
        if let refusal = error as? WiltedCloudSpendRefusal { return refusal.reason }
        if let blocked = error as? WiltedCloudRetryBlocked { return blocked.reason }
        if error is WiltedCloudNotSetUp { return WiltedCloudNotSetUp.reason }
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
            case .speechServiceWaiting: return "speechServiceWaiting"
            }
        }
        if let code = (error as? ProducerError)?.code { return code.rawValue }
        return "preparationFailed"
    }
#endif

    /// What a row says once its preparation owns the single run slot.
    nonisolated static let preparingStage = "Preparing…"

    /// What a row says while the worker waits for the speech service to recover.
    nonisolated static let speechWaitLabel = "Waiting · Speech service not responding"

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
#if canImport(WiltedProducer)
        if cancelCloudLimitBusyWaiter(episode.id) { return }
        if hasActiveCloudPreparation(episode.id) {
            cancelCloudPreparationLocally(episodeID: episode.id)
            return
        }
#endif
        if cancelDeferredPreparation(episode.id) { return }
        podcastPreparationTasks[episode.id]?.cancel()
    }

    /// Stops a run that is still waiting for the slot, from Larder, where the
    /// waiting run is named but its episode row is not in reach. The gate lets
    /// a queued caller leave at the moment it is cancelled rather than when
    /// the run ahead of it finishes, so the row clears now.
    func cancelWaitingPreparation(_ waiting: WiltedMacWaitingPreparation) {
#if canImport(WiltedProducer)
        if cancelCloudLimitBusyWaiter(waiting.id) { return }
        if hasActiveCloudPreparation(waiting.id) {
            cancelCloudPreparationLocally(episodeID: waiting.id)
            return
        }
#endif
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

#if canImport(WiltedProducer)
// MARK: - Cloud spend admission

extension WiltedMacModel {
    /// The one admission check every Cloud preparation passes: Immediate,
    /// manual Prepare and Prepare Again (Off-peak and the after-Quit helper
    /// never start Cloud work). A Local policy returns nil and is untouched. A
    /// Cloud policy reserves its worst-case cost under the 30-day limit or
    /// throws a `WiltedCloudSpendRefusal` (`limitReached` for settled spend,
    /// `limitBusy` for open reservations).
    ///
    /// Quit safety: a foreground run registers in `cloudPreparationEpisodes`
    /// on the line before it calls this, and this refuses (as a cancellation,
    /// with no reservation) once closing or Quit has begun. Both run on the main
    /// actor with no suspension between them, so a Cloud run is either in the
    /// set the Quit sweep cancels or refused here. A Cloud policy with no config
    /// fails with `WiltedCloudNotSetUp` before any reservation.
    ///
    /// Every Cloud job holds the cross-process job lock (`holdsJobLock`) from before
    /// its ticket is claimed until its spend is concluded. A Cloud policy that
    /// resolved after the lock was skipped (the setting changed in between) throws
    /// `WiltedCloudJobBusy`, so no job ever runs unlocked.
    func admitCloudSpend(
        policy: PodcastPreparationPolicySnapshot, episode: WiltedMacEpisode, opening: Date?,
        holdsJobLock: Bool = true, pipeline: PodcastPreparationPipeline? = nil,
        retryReconciler: WiltedCloudRetryReconciler? = nil, now: Date = Date()
    ) async throws -> WiltedCloudSpendReservation? {
        guard policy.transcriptionModel == .cloud else { return nil }
        guard !isClosingTemporaryState, !isQuitInProgress else { throw CancellationError() }
        guard policy.cloudTranscription != nil else { throw WiltedCloudNotSetUp() }
        guard holdsJobLock else { throw WiltedCloudJobBusy() }
        // Under the lock and before any new reservation: settle what earlier jobs for this
        // episode left (an unconfirmed submit, a still-open job, a paid result nobody saved).
        try await reconcileBeforeCloudRetry(
            policy: policy, episode: episode, pipeline: pipeline, reconciler: retryReconciler)
        guard !isClosingTemporaryState, !isQuitInProgress else { throw CancellationError() }
        return try await WiltedCloudSpendAdmission.admit(
            directory: libraryURL.deletingLastPathComponent(), episodeID: episode.id, title: episode.title,
            windowOpening: opening, duration: episode.sourceDurationSeconds ?? episode.durationSeconds,
            caps: Self.loadAutomationSettings(from: preferences).cloudSpendCaps,
            admittedImageDigest: policy.cloudTranscription?.imageDigest,
            currentImageDigest: cloudTranscriptionConfiguration?.imageDigest, now: now
        )
    }

    /// Settles (or releases) a Cloud reservation from the run's journal once the
    /// run has ended, however it ended. It runs detached so a cancelled run
    /// still settles. Returns the worker's execution report when there was one.
    func concludeCloudSpend(
        _ reservation: WiltedCloudSpendReservation?, episode: WiltedMacEpisode, attempt: PreparationAttemptIdentity
    ) async -> WiltedCloudExecutionReport? {
        guard let reservation, let store, let itemID = try? ItemID(rawValue: episode.id) else { return nil }
        let directory = libraryURL.deletingLastPathComponent()
        return await Task.detached {
            // A journal that cannot be read keeps the worst case; an empty one
            // proves the run never started a Cloud job.
            let entries = try? await store.preparationJournal(
                for: PodcastPreparationPipeline.requestID(for: itemID), attempt: attempt)
            let progress = entries?.map { (stage: $0.status.step ?? "", detail: $0.status.detail) }
            // Cloud rows carry the job's request ID (and the execution name once submitted) as fields.
            let notes = (entries ?? []).compactMap { entry -> WiltedCloudJobNote? in
                guard let step = entry.status.step, step.hasPrefix("cloud.") else { return nil }
                return WiltedCloudJobNote.parse(
                    stage: step, detail: entry.status.detail,
                    executionName: entry.status.executionName, requestID: entry.status.requestID)
            }
            return await WiltedCloudSpendAdmission.conclude(
                reservation, directory: directory, progress: progress, notes: notes)
        }.value
    }
}

extension WiltedOffPeakEpisodeRecord {
    /// Finishes the episode in its window record and carries a Cloud job's
    /// execution seconds and estimated cost when the worker reported them.
    @MainActor
    func finish(
        _ outcome: WiltedWindowRecord.Outcome, startedAt: Date? = nil, reason: String? = nil,
        finishedAt: Date, transcriptionSeconds: Double? = nil, cloud: WiltedCloudExecutionReport?,
        location: WiltedWindowRecord.Location? = nil
    ) async {
        guard let cloud, let opening else {
            await finish(outcome, startedAt: startedAt, reason: reason, finishedAt: finishedAt,
                         transcriptionSeconds: transcriptionSeconds, location: location)
            return
        }
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: directory, opening: opening, itemID: itemID, title: title,
            startedAt: startedAt, finishedAt: finishedAt, outcome: outcome, failureReason: reason,
            transcriptionSeconds: transcriptionSeconds, cloudExecutionSeconds: cloud.seconds,
            estimatedUSD: WiltedCloudPricing.settledUSD(seconds: cloud.seconds), location: location
        )
    }
}
#endif
