import Foundation
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

/// W-INV-056: a speech service that stays down parks a preparation instead of
/// failing it. Only the recurring probe below resumes a parked ticket; relaunch
/// recovery, the non-off-peak retry timer, `startEligibleAutomaticPreparations`
/// and the after-Quit helper all leave it parked.
extension WiltedMacModel {
    private static let speechProbeLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "SpeechServiceProbe")

    /// What a parked row says.
    nonisolated static let speechServiceWaitingStage = "Waiting for the speech service"

    /// The row text of a Prepare Again run that ended because the service was down.
    nonisolated static let prepareAgainSpeechDownNote = "Prepare Again stopped: the speech service is down."

    /// Hover text for a parked row.
    nonisolated static let speechServiceWaitingHelp =
        "The speech service is not responding. Wilted checks every 5 minutes and continues when it is back."

    /// How often the probe asks the speech service while anything is parked.
    nonisolated static let speechServiceProbeInterval: Duration = .seconds(5 * 60)

    /// The probe timer's slot in `preparationRetryTimers`, so Quit and teardown cancel it with the rest.
    nonisolated static let speechServiceProbeTimerKey = "speech-service-probe"

    /// The row's hover text while this episode is parked for the speech service.
    func speechServiceWaitHelp(for episodeID: String) -> String? {
        deferredAutomaticPreparations.contains { $0.episodeID == episodeID && $0.speechWait }
            ? Self.speechServiceWaitingHelp : nil
    }

    private var hasSpeechWaitingDeferral: Bool {
        deferredAutomaticPreparations.contains { $0.speechWait && !$0.processingPolicy.isOffPeak }
    }

    /// Starts the recurring 5-minute probe unless it already runs. It runs only
    /// while a non-off-peak speech-parked ticket exists and stops by itself
    /// afterwards. Off-peak members never arm it: they resume at an opening.
    func armSpeechServiceProbe() {
        let key = Self.speechServiceProbeTimerKey
        guard !isClosingTemporaryState, store != nil, preparationRetryTimers[key] == nil else { return }
        preparationRetryTimers[key] = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.speechServiceProbeInterval) } catch { return }
                guard let self, !Task.isCancelled else { return }
                await self.runSpeechServiceProbeTick()
                // No suspension between this check and clearing the slot, so a run that parks
                // meanwhile either is seen here or finds the slot empty and re-arms.
                if !self.hasSpeechWaitingDeferral {
                    self.preparationRetryTimers[key] = nil
                    return
                }
            }
        }
    }

    /// One probe tick: asks the speech service once when a non-off-peak parked
    /// ticket is due, and on success resumes every due ticket as a new attempt.
    func runSpeechServiceProbeTick(at now: Date = Date()) async {
        guard !isClosingTemporaryState, let store, let pipeline = podcastPreparationPipeline,
              let waiting = try? await store.speechServiceWaitingWorkTickets() else { return }
        let due = waiting.filter { ticket in
            ticket.nextEligibleAt.map { $0.date <= now } ?? true
                && ticket.processingPolicy.flatMap { try? JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: $0) }?
                    .isOffPeak != true
        }.sorted { ($0.requestSequence, $0.subjectID) < ($1.requestSequence, $1.subjectID) }
        guard !due.isEmpty, await pipeline.probeSpeechService() else { return }
        for ticket in due {
            guard !isClosingTemporaryState, self.store === store else { return }
            await resumeSpeechParkedPreparation(ticket, in: store, at: now)
        }
    }

    /// Resumes one parked ticket after a successful probe. The ticket was admitted
    /// already, so the feed's auto-prepare setting and Keep membership are not asked
    /// again; the episode, its input and its saved policy must still be valid.
    /// `processingOverride` is the Google Cloud switch: Cloud needs no off-peak window, so the
    /// ticket's saved policy is replaced by it.
    func resumeSpeechParkedPreparation(
        _ parked: WorkTicket, in store: LocalLibraryStore, at now: Date,
        processingOverride: WiltedAutomationProcessingPolicy? = nil
    ) async {
        let subjectID = parked.subjectID
        guard !isWithdrawnDeferredPreparation(subjectID, sequence: parked.requestSequence),
              preparationRequestSequences[subjectID].map({ $0 <= parked.requestSequence }) ?? true,
              canDispatchScheduledPreparation(subjectID), podcastPreparationTasks[subjectID] == nil,
              let episode = episodes.first(where: { $0.id == subjectID }), !episode.isAudiobook,
              let itemID = try? ItemID(rawValue: subjectID),
              let current = try? await store.workTicket(kind: .podcastPreparation, subjectID: subjectID),
              current.isSpeechServiceWaiting, current.requestSequence == parked.requestSequence,
              canProjectRecoveredPreparation(current),
              let snapshotData = current.policySnapshot,
              let snapshot = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: snapshotData)
        else { return }
        let processing: WiltedAutomationProcessingPolicy
        if let processingOverride {
            processing = processingOverride
        } else if let data = current.processingPolicy {
            guard let decoded = try? JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: data),
                  !decoded.isOffPeak else { return }
            processing = decoded
        } else {
            processing = .immediate
        }
        do {
            guard try await store.removalKind(for: itemID) == nil,
                  try await store.cloudPreparationImportState(for: itemID) == .none,
                  try await store.requiresForcedRedownload(for: itemID) == false,
                  let download = try await store.download(for: itemID), download.status == .completed,
                  let audioURL = download.localURL, FileManager.default.fileExists(atPath: audioURL.path),
                  let held = await refreshPossibleDuplicateHolds(from: store), !held.contains(subjectID),
                  let contentHash = download.contentHash, !contentHash.isEmpty else { return }
            try await store.requirePodcastEpisodeLocalAdmission(episodeID: itemID)
            guard try await backgroundInputIsUnprepared(itemID, contentHash: contentHash, ticket: current, in: store)
            else { return }
        } catch {
            return
        }
        guard !isClosingTemporaryState, self.store === store, podcastPreparationTasks[subjectID] == nil,
              canDispatchScheduledPreparation(subjectID),
              (try? await store.resumeSpeechServiceWaitingWorkTicket(
                subjectID: subjectID, requestSequence: parked.requestSequence, at: Timestamp(now))) != nil
        else { return }
        Self.speechProbeLog.info("speech service is back; resuming a parked preparation")
        adoptAdmittedPreparation(sequence: parked.requestSequence, for: subjectID)
        if prepareEpisode(episode, policySnapshot: snapshot, automatic: true, processingPolicy: processing, at: now) {
            removeDeferredAutomaticPreparation(subjectID, leaveQueue: false, preservePreference: true)
        }
    }

    /// What a run does when the pipeline reports that the speech service stayed
    /// down. A normal run's ticket is already parked in the store, so the row and
    /// the probe follow it. A run that replaces Ready audio never parks
    /// (W-INV-051): its ticket ends cancelled with the reason, the Ready audio
    /// is kept, and its row says the service is down.
    func finishSpeechServiceWait(
        _ episode: WiltedMacEpisode, attempt: PreparationAttemptIdentity,
        policySnapshot: PodcastPreparationPolicySnapshot, processing: WiltedAutomationProcessingPolicy?,
        preservesReady: Bool
    ) async {
        guard isCurrentPreparationAttempt(attempt, for: episode.id) else { return }
        if preservesReady {
            await recordWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episode.id, requestSequence: attempt.requestSequence,
                state: .cancelled, failureKind: WorkTicketSpeechWait.waiting.rawValue,
                expectedAttempt: attempt, requiresAttempt: true)
            guard isCurrentPreparationAttempt(attempt, for: episode.id) else { return }
            prepareAgainRows[episode.id] = WiltedMacPrepareAgainRow(phase: .note(Self.prepareAgainSpeechDownNote))
            podcastOperationMessage = "\(episode.title): \(Self.prepareAgainSpeechDownNote)"
            return
        }
        guard let store,
              let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episode.id),
              ticket.isSpeechServiceWaiting, ticket.requestSequence == attempt.requestSequence,
              isCurrentPreparationAttempt(attempt, for: episode.id) else { return }
        parkAdmittedPreparation(episode, ticket: ticket, processing: processing ?? .immediate, snapshot: policySnapshot)
        podcastOperationMessage = "\(episode.title): \(Self.speechServiceWaitingStage). Wilted continues when it is back."
    }
}
#endif
