import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

/// Google Cloud has no off-peak window to wait for: it does not load the Mac, so
/// automatic preparation under the Off-peak policy runs at once when the
/// Transcription choice is Google Cloud. Downloads keep their own policy.
extension WiltedMacModel {
    /// The processing policy an automatic preparation is admitted under.
    ///
    /// Off-peak with Google Cloud is `.immediate`, so nothing waits for a window
    /// and spend admission is given no window (only the 30-day cap applies). Every
    /// other pair is unchanged: Manual stays Manual, and On this Mac keeps Off-peak.
    nonisolated static func effectiveAutomaticProcessing(
        policy: WiltedAutomationProcessingPolicy, transcription: WiltedAutomationTranscriptionModel
    ) -> WiltedAutomationProcessingPolicy {
        if transcription.isCloud, policy.isOffPeak { return .immediate }
        return policy
    }

#if canImport(WiltedProducer)
    /// Called when the Transcription choice changes to Google Cloud. Starts every
    /// deferred automatic preparation through the automatic path (so a held
    /// episode stays deferred), and resumes tickets parked for the speech service,
    /// which Google Cloud does not need. Switching back to On this Mac does nothing
    /// here: running work keeps running and new work defers again.
    @MainActor
    func startDeferredPreparationsForCloud(at date: Date = Date()) async {
        guard !isClosingTemporaryState else { return }
        await resumeSpeechParkedPreparationsForCloud(at: date)
        let jobs = deferredAutomaticPreparations.filter {
            !$0.speechWait && !$0.policySnapshot.isCloudLimitTakeover
                && !hasActiveCloudPreparation($0.episodeID)
                && !isWaitingForCloudLimitSettlement($0.episodeID)
        }.sorted { ($0.requestSequence ?? Int.max) < ($1.requestSequence ?? Int.max) }
        for deferred in jobs {
            guard podcastPreparationTasks[deferred.episodeID] == nil,
                  !hasDeferredPreparationWithdrawal(deferred.episodeID, sequence: deferred.requestSequence),
                  deferred.notBefore.map({ date >= $0 }) ?? true,
                  !automaticWorkIsHeld(deferred.episodeID) else { continue }
            guard deferred.requestSequence.map({ preparationRequestSequences[deferred.episodeID] == $0 }) ?? true,
                  let episode = episodes.first(where: { $0.id == deferred.episodeID }),
                  !hiddenEpisodeIDs.contains(episode.id), episode.removalKind == nil, episode.retiredAt == nil,
                  episode.downloadState == .completed, !episode.preparationState.isPrepared else {
                removeDeferredAutomaticPreparation(deferred.episodeID)
                continue
            }
            preparationQueue.leave(deferred.episodeID)
            if prepareEpisode(episode, policySnapshot: deferred.policySnapshot, automatic: true,
                              processingPolicy: .immediate, at: date) {
                removeDeferredAutomaticPreparation(deferred.episodeID, leaveQueue: false, preservePreference: true)
            } else {
                preparationQueue.enter(WiltedMacWaitingPreparation(
                    id: episode.id, title: episode.title, source: episode.feedTitle))
            }
        }
    }

    @MainActor
    private func resumeSpeechParkedPreparationsForCloud(at date: Date) async {
        guard let store, let waiting = try? await store.speechServiceWaitingWorkTickets() else { return }
        for ticket in waiting.sorted(by: { ($0.requestSequence, $0.subjectID) < ($1.requestSequence, $1.subjectID) }) {
            guard !isClosingTemporaryState, self.store === store else { return }
            guard !ticket.hasCloudPreparationMark else { continue }
            await resumeSpeechParkedPreparation(ticket, in: store, at: date, processingOverride: .immediate)
        }
    }
#endif
}
