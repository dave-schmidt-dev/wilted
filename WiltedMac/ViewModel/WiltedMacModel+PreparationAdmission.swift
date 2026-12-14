import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

/// A preparation request's place in line: its persisted sequence and the
/// gate reservation that holds that place. Both are taken in one synchronous
/// step, so the order is fixed before the run awaits anything.
struct WiltedMacPreparationAdmission {
    let sequence: Int
    let reservation: WiltedPreparationGate.Reservation
}

extension WiltedMacModel {
#if DEBUG
    /// Test seam: runs before a queued request's `.pending` write with the
    /// subject and sequence, so a test can make one write slow and prove that
    /// the order at the gate was fixed before any write landed. Production
    /// leaves this nil.
    nonisolated(unsafe) static var queuedPreparationWriteDelayForTesting: (@Sendable (String, Int) async -> Void)?
    /// Test seam: makes the `.pending` write for this subject and sequence read
    /// as not saved. Production leaves this nil.
    nonisolated(unsafe) static var queuedPreparationWriteFailureForTesting: (@Sendable (String, Int) -> Bool)?
    /// Test seam: makes the library refresh after a successful podcast run throw.
    nonisolated(unsafe) static var libraryReloadFailureForTesting: (@Sendable () -> Bool)?
    /// Test seam: holds a `.running` write until the closure returns, so a test can
    /// replace or cancel a request while its running write is in flight.
    nonisolated(unsafe) static var runningPreparationWriteDelayForTesting: (@Sendable (String, Int) async -> Void)?
    /// Test seam: makes a `.running` acknowledgement (article or podcast) read as not saved.
    nonisolated(unsafe) static var runningPreparationWriteFailureForTesting: (@Sendable (String, Int) -> Bool)?
#endif

    /// Takes this subject's request sequence and its place at the gate, with no
    /// suspension in between. Nothing is written here: the run task records
    /// `.pending`, waits its turn, and only then records `.running`, which is
    /// the one attempt an admitted run costs.
    func reservePreparationAdmission(for subjectID: String) -> WiltedMacPreparationAdmission {
        let sequence = consumePreparationRequest(for: subjectID)
        return WiltedMacPreparationAdmission(
            sequence: sequence, reservation: preparationGate.reserve(sequence: sequence)
        )
    }

    /// Records a request that is accepted but not yet running: `.pending`,
    /// carrying its sequence and the policy frozen at admission, with no attempt
    /// spent. A queued run stays in this state, truthfully, until it owns the
    /// slot. Returns false when the request was not durably saved as this
    /// sequence's pending ticket; the caller must then give its place back and
    /// not run.
    func recordQueuedPreparation(
        kind: WorkTicketKind, subjectID: String, sequence: Int,
        policySnapshot: Data? = nil, processingPolicy: Data? = nil
    ) async -> Bool {
#if DEBUG
        await Self.queuedPreparationWriteDelayForTesting?(subjectID, sequence)
        if Self.queuedPreparationWriteFailureForTesting?(subjectID, sequence) == true { return false }
#endif
        let ticket = await recordWorkTicketTransition(
            kind: kind, subjectID: subjectID, requestSequence: sequence, state: .pending,
            policySnapshot: policySnapshot, processingPolicy: processingPolicy, admitting: true
        )
        guard let ticket, ticket.requestSequence == sequence else { return false }
        return ticket.state == .pending || (ticket.state == .deferred
            && ticket.failureKind == WorkTicketStartupInterruption.interrupted.rawValue)
    }

    /// Records that a request owns the slot and returns the persisted running
    /// ticket, or nil when the write was not acknowledged for this sequence.
    func recordRunningPreparation(
        kind: WorkTicketKind, subjectID: String, sequence: Int,
        policySnapshot: Data? = nil, failureKind: String? = nil,
        admitting: Bool = false, at date: Date = Date(),
        offPeakDispatch: WiltedOffPeakDispatchContext? = nil
    ) async -> WorkTicket? {
#if DEBUG
        await Self.runningPreparationWriteDelayForTesting?(subjectID, sequence)
        if Self.runningPreparationWriteFailureForTesting?(subjectID, sequence) == true { return nil }
#endif
        let ticket = await recordWorkTicketTransition(
            kind: kind, subjectID: subjectID, requestSequence: sequence, state: .running,
            policySnapshot: policySnapshot, failureKind: failureKind, admitting: admitting, at: date,
            offPeakDispatch: offPeakDispatch
        )
        guard let ticket, ticket.state == .running, ticket.requestSequence == sequence else { return nil }
        if let offPeakDispatch, ticket.attemptCount != offPeakDispatch.member.attemptCount + 1 { return nil }
        return ticket
    }

    /// A worker run that succeeded: writes its one terminal outcome, then
    /// refreshes the library. A refresh that fails afterwards is reported on its
    /// own and never flips the finished row to failed or attempts a second
    /// terminal write.
    func finishSuccessfulPreparation(
        episode: WiltedMacEpisode, itemID: ItemID, summary: String,
        requestSequence: Int, attempt: PreparationAttemptIdentity
    ) async {
        self.podcastOperationMessage = "\(episode.title): \(summary)"
        await self.recordWorkTicketTransition(
            kind: .podcastPreparation, subjectID: episode.id,
            requestSequence: requestSequence, state: .succeeded, expectedAttempt: attempt, requiresAttempt: true
        )
        // The attempt already has its one terminal outcome. A failure to
        // refresh the library afterwards is reported on its own and must
        // not flip the finished row to failed or attempt a second write.
        do {
            if let store = self.store {
#if DEBUG
                if Self.libraryReloadFailureForTesting?() == true { throw CancellationError() }
#endif
                let values = try await self.loadLibrary(from: store)
                self.articles = values.articles
                if self.applyEpisodes(values.episodes) {
                    self.providerEpisodeReplies = values.episodes.latestProviderReplies
                }
                self.subscriptions = values.subscriptions
                // The reload derives preparation state from the durable
                // outcome row this run just wrote, with this run's own
                // journalled detail (already carrying the ad count) as the
                // label. But `applyEpisodes` carries this episode's *prior*
                // in-memory `.preparing` back onto the reloaded row, because
                // this task is still tracked as running until the outer
                // `defer` clears it once this closure returns -- so the
                // freshly derived state has to be re-applied for this one
                // episode now, rather than left for `applyingRunningPreparations`
                // to overwrite.
                if let derived = values.episodes.first(where: { $0.id == episode.id })?.preparationState {
                    self.updateEpisode(episode.id) { $0.preparationState = derived }
                }
            }
        } catch {
            Self.workTicketLog.warning(
                "library refresh after preparation failed: \(self.episodeLogContext(episode.id, requestSequence: requestSequence, attempt: attempt.attemptCount), privacy: .public) error=\(LogSafeError.describe(error), privacy: .public)"
            )
            self.podcastOperationMessage = "\(episode.title): prepared, but the library could not be refreshed."
        }
        await self.reloadPreparedPlayback(episode.id, itemID: itemID)
        await self.refreshLifetimeStatistics()
    }

    /// What an article request says when its durable ticket could not be written.
    nonisolated static let articlePreparationNotSavedDetail =
        "Preparation could not start because its request was not saved. Try again."

    /// Whether `attempt` is still the generation this episode's row belongs to.
    /// A newer request or attempt replaces the publication record, so a late
    /// callback from a cancelled attempt reads false and must not touch the row.
    func isCurrentPreparationAttempt(_ attempt: PreparationAttemptIdentity, for episodeID: String) -> Bool {
        preparationPublicationRequests[episodeID]?.attempt == attempt
    }

    /// A stopped run's row, unless a newer attempt now owns it.
    func finishCancelledPreparationAttempt(
        _ episodeID: String, attempt: PreparationAttemptIdentity, again: Bool
    ) {
        guard isCurrentPreparationAttempt(attempt, for: episodeID) else { return }
        markPreparationCancelled(episodeID, again: again)
    }

    /// A failed run's row and message, unless a newer attempt now owns it.
    func finishFailedPreparationAttempt(
        _ episode: WiltedMacEpisode, attempt: PreparationAttemptIdentity, error: any Error, again: Bool
    ) {
        guard isCurrentPreparationAttempt(attempt, for: episode.id) else { return }
        markPreparationFailed(episode, error: error, again: again)
    }

    /// Shows a labelling wait the run parked itself on, unless the attempt that
    /// parked it has been replaced by the time the ticket is read back.
    func showLabellerWaitingAttempt(_ episodeID: String, attempt: PreparationAttemptIdentity) async {
        guard isCurrentPreparationAttempt(attempt, for: episodeID) else { return }
        let stage: String
        if let store,
           let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episodeID),
           let wait = LabellingWait(ticket) {
            stage = WiltedMacLabellerWait.rowLabel(wait)
        } else {
            stage = Self.preparationQueuedStage
        }
        // The read suspended: a newer attempt may have taken the row meanwhile.
        guard isCurrentPreparationAttempt(attempt, for: episodeID) else { return }
        updateEpisode(episodeID) { $0.preparationState = .preparing(stage: stage) }
        // Republish so the iPhone replaces any lingering queued/active status for
        // this acknowledged generation (same attempt ID; LibraryStateDiffer still
        // emits an entry change because state/detail moved).
        librarySyncController?.requestPublish()
    }
}
#endif
