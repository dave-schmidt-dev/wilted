import Foundation
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

extension WiltedMacModel {
    private static let preparationRecoveryLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "PreparationRecovery")

    /// Resumes existing durable demand after the library and raw Keep queue load.
    /// A pending download reservation is distinct from an admitted preparation.
    func restorePendingPodcastPreparations(
        in recoveringStore: LocalLibraryStore, at date: Date = Date(), excluding excludedIDs: Set<String> = []
    ) async {
        guard !isClosingTemporaryState, store === recoveringStore else { return }
        let attempt = startupAttemptCount
        var recoveryFailed = false
        do {
            let tickets = try await recoveringStore.workTickets().filter {
                $0.kind == .podcastPreparation && ($0.state == .pending || $0.state == .deferred)
            }.sorted {
                if $0.requestSequence != $1.requestSequence { return $0.requestSequence < $1.requestSequence }
                if $0.requestedAt != $1.requestedAt { return $0.requestedAt.date < $1.requestedAt.date }
                return $0.subjectID < $1.subjectID
            }
            let kept = Set(try await recoveringStore.podcastQueueState().episodeIDs.map(\.rawValue))
            // Starting a run reserves its place at the gate synchronously. Every
            // start is collected here, in stored sequence order, and performed
            // together after the loop: the awaits above and below may not let
            // one recovered ticket reserve ahead of an earlier one.
            var starts: [() -> Void] = []
            for ticket in tickets {
                guard !isClosingTemporaryState, store === recoveringStore, startupAttemptCount == attempt else { return }
                guard kept.contains(ticket.subjectID), podcastQueueIDs.contains(ticket.subjectID),
                      !excludedIDs.contains(ticket.subjectID), podcastPreparationTasks[ticket.subjectID] == nil,
                      let episode = episodes.first(where: { $0.id == ticket.subjectID }),
                      !episode.isAudiobook, episode.removalKind == nil, episode.retiredAt == nil,
                      !hiddenEpisodeIDs.contains(episode.id), episode.downloadState == .completed,
                      !episode.preparationState.isPrepared else { continue }
                // A flagged lookalike waits for the owner's answer; its ticket stays pending.
                guard !automaticWorkIsHeld(episode.id) else { continue }
                // Malformed persisted policy must never become today's settings.
                let snapshot: PodcastPreparationPolicySnapshot?
                let processing: WiltedAutomationProcessingPolicy?
                do {
                    snapshot = try ticket.policySnapshot.map {
                        try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: $0)
                    }
                    processing = try ticket.processingPolicy.map {
                        try JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: $0)
                    }
                } catch {
                    recoveryFailed = true
                    Self.preparationRecoveryLog.warning("Invalid saved preparation policy: \(self.episodeLogContext(ticket.subjectID, requestSequence: ticket.requestSequence, attempt: ticket.attemptCount), privacy: .public) error=\(String(describing: error), privacy: .public)")
                    continue
                }
                if processing != nil, snapshot == nil {
                    recoveryFailed = true
                    Self.preparationRecoveryLog.warning("Missing saved preparation snapshot: \(self.episodeLogContext(ticket.subjectID, requestSequence: ticket.requestSequence, attempt: ticket.attemptCount), privacy: .public)")
                    continue
                }
                // A ticket deferred by its own run (`deferRunningWorkTicket`)
                // waits here for its time like any admission deadline.
                let waitingForDeadline = ticket.nextEligibleAt.map { $0.date > date } ?? false
                if let snapshot {
                    // A saved admission without a processing window was already
                    // runnable, including explicit Prepare under current Manual.
                    let admittedProcessing = processing ?? .immediate
                    let originalPlan = WiltedAutomationCoordinator.preparationPlan(
                        processingPolicy: admittedProcessing, at: date)
                    guard originalPlan != .skip else { continue }
                    let plan = waitingForDeadline ? .deferUntilOffPeak : originalPlan
                    switch plan {
                    case .skip: continue
                    case .prepareNow:
                        starts.append {
                            self.adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
                            self.removeDeferredAutomaticPreparation(episode.id)
                            self.prepareEpisode(episode, policySnapshot: snapshot, automatic: true)
                        }
                    case .deferUntilOffPeak:
                        starts.append {
                            self.parkAdmittedPreparation(episode, ticket: ticket, processing: admittedProcessing, snapshot: snapshot)
                        }
                    }
                } else {
                    // Unadmitted reservations cannot acquire today's policy
                    // before their durable eligibility deadline.
                    guard !waitingForDeadline else { continue }
                    // No worker policy was admitted yet. Preserve the ordinary
                    // download-arrival authority, including feed Off and Manual.
                    guard !(await automaticPreparationSuppressed(for: episode)) else { continue }
                    guard !isClosingTemporaryState, store === recoveringStore, startupAttemptCount == attempt,
                          podcastQueueIDs.contains(episode.id), podcastPreparationTasks[episode.id] == nil,
                          !hiddenEpisodeIDs.contains(episode.id),
                          episodes.contains(where: { $0.id == episode.id && $0.removalKind == nil
                              && $0.retiredAt == nil && !$0.isAudiobook && $0.downloadState == .completed
                              && !$0.preparationState.isPrepared }) else { continue }
                    guard automationSettings.prepareEverythingDownloaded
                        || WiltedAutomationCoordinator.preparationPlan(
                            processingPolicy: automationSettings.processingPolicy, at: date) != .skip else { continue }
                    starts.append {
                        self.adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
                        if self.automationSettings.prepareEverythingDownloaded { self.prepareEpisode(episode, automatic: true) }
                        else { self.admitAutomaticPreparation(for: episode, at: date) }
                    }
                }
            }
            guard !isClosingTemporaryState, store === recoveringStore, startupAttemptCount == attempt else { return }
            for start in starts { start() }
        } catch {
            recoveryFailed = true
            Self.preparationRecoveryLog.warning("Pending preparation recovery stopped: \(String(describing: error), privacy: .public)")
        }
        if recoveryFailed, podcastOperationMessage == nil, !isClosingTemporaryState,
           store === recoveringStore, startupAttemptCount == attempt {
            podcastOperationMessage = "Some saved preparations could not be restored. Prepare them again from Larder."
        }
    }

    /// Parks preparations their own run deferred while this process was
    /// running (`deferRunningWorkTicket`), so the ticket-drain tick starts
    /// each once its time passes without the owner pressing anything.
    /// Bootstrap parks the ones found at launch through
    /// `restorePendingPodcastPreparations`; this covers the rest.
    ///
    /// Idempotent: a ticket already parked or still running here is skipped.
    /// A ticket whose request this process has since replaced (a newer
    /// sequence held in memory and not yet saved) is stale and is skipped.
    /// Queue fairness: a parked ticket keeps its original request sequence,
    /// so other tickets prepare while it waits, and once its time passes the
    /// gate orders it ahead of later requests; it never preempts a run.
    func parkDeferredPreparationTickets() async {
        guard !isClosingTemporaryState, let parkingStore = store else { return }
        let tickets: [WorkTicket]
        do {
            tickets = try await parkingStore.deferredWorkTickets(kind: .podcastPreparation)
                .sorted { $0.requestSequence < $1.requestSequence }
        } catch {
            Self.preparationRecoveryLog.warning("Deferred preparation read failed: \(String(describing: error), privacy: .public)")
            return
        }
        for ticket in tickets {
            guard !isClosingTemporaryState, store === parkingStore else { return }
            let id = ticket.subjectID
            guard ticket.nextEligibleAt != nil, podcastPreparationTasks[id] == nil,
                  !deferredAutomaticPreparations.contains(where: { $0.episodeID == id }),
                  preparationRequestSequences[id].map({ $0 == ticket.requestSequence }) ?? true,
                  (preparationPublicationRequests[id]?.requestSequence ?? ticket.requestSequence) <= ticket.requestSequence,
                  podcastQueueIDs.contains(id), !hiddenEpisodeIDs.contains(id),
                  let episode = episodes.first(where: { $0.id == id }),
                  !episode.isAudiobook, episode.removalKind == nil, episode.retiredAt == nil,
                  episode.downloadState == .completed, !episode.preparationState.isPrepared else { continue }
            let snapshot: PodcastPreparationPolicySnapshot
            let processing: WiltedAutomationProcessingPolicy?
            do {
                guard let data = ticket.policySnapshot else { continue }
                snapshot = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: data)
                processing = try ticket.processingPolicy.map {
                    try JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: $0)
                }
            } catch {
                Self.preparationRecoveryLog.warning("Invalid deferred preparation policy: \(self.episodeLogContext(id, requestSequence: ticket.requestSequence, attempt: ticket.attemptCount), privacy: .public) error=\(String(describing: error), privacy: .public)")
                continue
            }
            parkAdmittedPreparation(episode, ticket: ticket, processing: processing ?? .immediate, snapshot: snapshot)
        }
    }

    /// The existing ticker owns both admission deadlines and original
    /// off-peak windows, using the same saved policy.
    private func parkAdmittedPreparation(
        _ episode: WiltedMacEpisode, ticket: WorkTicket,
        processing: WiltedAutomationProcessingPolicy, snapshot: PodcastPreparationPolicySnapshot
    ) {
        adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
        deferredAutomaticPreparations.removeAll { $0.episodeID == episode.id }
        deferredAutomaticPreparations.append(DeferredAutomaticPreparation(
            episodeID: episode.id, processingPolicy: processing, policySnapshot: snapshot,
            notBefore: ticket.nextEligibleAt?.date))
        preparationQueue.enter(WiltedMacWaitingPreparation(id: episode.id, title: episode.title, source: episode.feedTitle))
        let stage: String
        if let wait = LabellingWait(ticket) {
            stage = WiltedMacLabellerWait.rowLabel(wait)
        } else {
            stage = Self.preparationQueuedStage
        }
        updateEpisode(episode.id) { $0.preparationState = .preparing(stage: stage) }
        // Same call as after `labellerWaiting`: republish the acknowledged generation's
        // waiting status so a queued/active line does not linger on the iPhone.
        librarySyncController?.requestPublish()
    }
}
#endif
