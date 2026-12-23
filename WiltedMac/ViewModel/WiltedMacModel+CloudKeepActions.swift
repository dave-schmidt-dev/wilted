import Foundation
import WiltedDomain
import WiltedProducer

/// The owner's own acts on a Google preparation: cancel, discard and Prepare.
extension WiltedMacModel {
    // MARK: Cancel and discard

    func hasActiveCloudPreparation(_ episodeID: String) -> Bool {
        if cloudPreparationOpenRequestIDs[episodeID] != nil { return true }
        if case .preparing? = cloudPreparationRowStates[episodeID] { return true }
        return false
    }

    /// Discards a marked ticket's run by request ID and settles the row
    /// cancelled. Returns false when the ticket holds no live mark.
    @discardableResult
    func discardCloudPreparationIfMarked(for episodeID: String, store: LocalLibraryStore) async -> Bool {
        guard let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episodeID),
              let mark = ticket.cloudPreparationMark, !ticket.state.isTerminal
        else { return false }
        await discardCloudPreparation(
            episodeID: episodeID, requestID: mark.requestID, requestSequence: ticket.requestSequence,
            store: store)
        return true
    }

    /// The ticket is settled before the network discard, so a Keep made while
    /// that call runs gets a new request ID instead of the dying one.
    func discardCloudPreparation(
        episodeID: String, requestID: String, requestSequence: Int, store: LocalLibraryStore
    ) async {
        cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
        setCloudPrepareRowState(.notPrepared, for: episodeID)
        let tracker = cloudPrepareTracker()
        _ = try? await store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: episodeID, requestSequence: requestSequence,
            to: .cancelled, at: Timestamp(cloudPrepareNowOverride?() ?? Date()))
        // The network part must not hold the caller, or land on a newer Keep.
        trackCloudPreparationOperation { await tracker.discard(requestID: requestID) }
    }

    /// Saves one cancellation in order. `cloudKeepRoute` and Prepare wait for it,
    /// so a late write can never cancel the newer request.
    func trackCloudWithdrawal(for episodeID: String, _ operation: @escaping @MainActor () async -> Void) {
        let token = UUID()
        let previous = cloudKeep.withdrawals[episodeID]?.task
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await operation()
            if self?.cloudKeep.withdrawals[episodeID]?.token == token {
                self?.cloudKeep.withdrawals[episodeID] = nil
            }
        }
        cloudKeep.withdrawals[episodeID] = (token, task)
        trackCloudPreparationOperation { await task.value }
    }

    func waitForCloudWithdrawal(of episodeID: String) async {
        while let withdrawal = cloudKeep.withdrawals[episodeID] { await withdrawal.task.value }
    }

    /// Whether the store says this episode's run was cancelled, once any cancellation is saved.
    func cloudPreparationIsCancelled(_ episodeID: String) async -> Bool {
        await waitForCloudWithdrawal(of: episodeID)
        guard let ticket = try? await store?.workTicket(kind: .podcastPreparation, subjectID: episodeID)
        else { return false }
        return ticket.state == .cancelled
    }

    func cancelCloudPreparationLocally(episodeID: String) {
        cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
        setCloudPrepareRowState(.notPrepared, for: episodeID)
        podcastOperationMessage = "Preparation cancelled."
        let store = self.store
        trackCloudWithdrawal(for: episodeID) { [weak self] in
            guard let self, let store else { return }
            await self.discardCloudPreparationIfMarked(for: episodeID, store: store)
        }
    }

    // MARK: Withdrawal

    /// Gives up a request's place, for a row that can no longer run: a retired,
    /// hidden, or removed episode. The sequence itself is not reused.
    /// Discards a marked Cloud run by its request ID and settles the ticket cancelled.
    func withdrawPreparationRequestAwaiting(for episodeID: String) async {
        preparationRequestSequences.removeValue(forKey: episodeID)
        if cloudPreparationOpenRequestIDs[episodeID] != nil
            || cloudPreparationRowStates[episodeID] != nil {
            cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
            setCloudPrepareRowState(.notPrepared, for: episodeID)
        }
        if let store, await discardCloudPreparationIfMarked(for: episodeID, store: store) { return }
        await recordWorkTicketTransition(kind: .podcastPreparation, subjectID: episodeID, state: .cancelled)
    }

    func withdrawPreparationRequest(for episodeID: String) {
        preparationRequestSequences.removeValue(forKey: episodeID)
        if cloudPreparationOpenRequestIDs[episodeID] != nil
            || cloudPreparationRowStates[episodeID] != nil {
            cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
            setCloudPrepareRowState(.notPrepared, for: episodeID)
        }
        trackCloudWithdrawal(for: episodeID) { [weak self] in
            guard let self else { return }
            if let store = self.store,
               await self.discardCloudPreparationIfMarked(for: episodeID, store: store) { return }
            await self.recordWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episodeID, state: .cancelled)
        }
    }

    // MARK: Prepare on a kept undownloaded episode

    /// Whether the owner's Prepare has no audio to work on yet and so takes the Keep route.
    func preparesWithoutLocalAudio(_ episode: WiltedMacEpisode) -> Bool {
        episode.downloadState != .completed && podcastQueueIDs.contains(episode.id)
            && !episode.isAudiobook && !episode.isReport && !isCloudLarderEpisode(episode.id)
    }

    /// Called by the row Prepare/Retry (and, in time, `wilted-ctl prepare`) for
    /// a kept episode with no local audio. Uses the same Cloud route; otherwise
    /// it downloads and prepares on this Mac.
    func prepareKeptUndownloadedEpisode(_ episode: WiltedMacEpisode) async {
        guard let store, !isClosingTemporaryState,
              let itemID = try? ItemID(rawValue: episode.id) else { return }
        guard !automaticWorkIsHeld(episode.id) else {
            podcastOperationMessage = "\(episode.title) may be a duplicate. Answer that first."
            return
        }
        await waitForCloudWithdrawal(of: episode.id)
        let existing: WorkTicket?
        do {
            existing = try await store.workTicket(kind: .podcastPreparation, subjectID: episode.id)
        } catch {
            podcastOperationMessage = "\(episode.title): preparation could not be checked. Try again."
            return
        }
        // An existing marked ticket already owns this episode's run; the tracker de-duplicates it.
        let stated = episode.sourceDurationSeconds ?? episode.durationSeconds
        if let existing, existing.state == .pending, let mark = existing.cloudPreparationMark {
            if automationSettings.transcriptionModel.isCloud { presentGoogleAIConsentIfNeeded() }
            guard let entries = try? await cloudSpendEntries() else {
                startCloudPreparation(from: existing, statedSeconds: stated)
                return
            }
            // Takes up the run wherever it stopped, including a failure not yet handed over.
            clearCloudPrepareRowState(for: episode.id)
            await resumeCloudPreparation(
                episodeID: episode.id, requestID: mark.requestID, ticket: existing,
                entries: entries, store: store)
            return
        }
        let route = await cloudKeepRoute(for: episode.id, store: store, requiresAutoPrepare: false)
        // The owner may have removed or downloaded the episode while the route was read.
        guard !isClosingTemporaryState, isLiveEpisode(episode.id),
              podcastDownloadTasks[episode.id] == nil else { return }
        switch route {
        case .cloud(let decision):
            let ticket = try? await store.armPreparationTicket(
                episodeID: itemID, policySnapshot: decision.policyData,
                at: Timestamp(cloudPrepareNowOverride?() ?? Date()))
            if startCloudPreparation(from: ticket, statedSeconds: decision.statedSeconds ?? stated) { return }
            if ticket?.keptPreparationRoute != nil {
                downloadEpisode(episode)
            } else {
                markCloudKeepFailure(for: episode.id)
            }
        case .cloudMarkFailed:
            markCloudKeepFailure(for: episode.id)
        case .local:
            if automationSettings.transcriptionModel.isCloud, cloudTranscriptionConfiguration == nil {
                podcastOperationMessage = "Google Cloud is not set up. Run \(PodcastCloudTranscriptionConfig.setupCommand)."
                return
            }
            let policy = Self.preparationPolicySnapshot(
                from: automationSettings, feedID: episode.feedID, preferences: preferences,
                cloudConfigURL: cloudTranscriptionConfigURL)
            // With Google Cloud selected, an episode Google may not fetch still uses the upload path.
            let saved = localPolicy(from: policy)?.withKeptRoute(.local) ?? policy.withKeptRoute(.uploadPath)
            guard let data = try? JSONEncoder().encode(saved),
                  let ticket = try? await store.armPreparationTicket(
                    episodeID: itemID, policySnapshot: data,
                    processingPolicy: keptProcessingData(.immediate),
                    at: Timestamp(cloudPrepareNowOverride?() ?? Date())) else { return }
            await proceedWithKeptRoute(episodeID: episode.id, sequence: ticket.requestSequence)
        }
    }

    func isLiveEpisode(_ episodeID: String) -> Bool {
        guard !hiddenEpisodeIDs.contains(episodeID),
              let row = episodes.first(where: { $0.id == episodeID }) else { return false }
        return row.removalKind == nil && row.retiredAt == nil
    }

    func markCloudKeepFailure(for episodeID: String) {
        // A download that began meanwhile brings its own preparation.
        guard podcastDownloadTasks[episodeID] == nil else { return }
        let text = WiltedCloudPrepareFailureText.fallback
        setCloudPrepareRowState(.failed(text), for: episodeID)
        podcastOperationMessage = "\(episodeTitle(episodeID)): \(text)"
    }

    func episodeTitle(_ episodeID: String) -> String {
        episodes.first(where: { $0.id == episodeID })?.title ?? "Episode"
    }

    /// The next preparation sequence, above both the model's high-water mark and a given row.
    func nextPreparationSequence(after sequence: Int? = nil) -> Int {
        let base = max(preparationRequestSequence, sequence ?? 0)
        preparationRequestSequence = base + 1
        preferences.set(preparationRequestSequence, forKey: Self.preparationRequestSequencePreferenceKey)
        return preparationRequestSequence
    }
}
