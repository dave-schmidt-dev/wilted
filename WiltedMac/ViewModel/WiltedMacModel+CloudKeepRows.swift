import Foundation
import WiltedDomain
import WiltedProducer

extension WiltedMacModel {
    // MARK: Reported row states

    func cloudReport(episodeID: String, requestID: String, state: WiltedCloudPrepareState) async {
        guard !isClosingTemporaryState, let store else { return }
        let ticket: WorkTicket?
        do {
            ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeID)
        } catch { return }
        // Only the request the ticket holds may change the row: a late answer
        // for a replaced or handed-over one changes nothing newer.
        guard let ticket, ticket.cloudPreparationMark?.requestID == requestID else {
            if cloudPreparationOpenRequestIDs[episodeID] == requestID { closeCloudPreparationRow(episodeID) }
            return
        }
        if ticket.state.isTerminal {
            switch state {
            case .ready, .discarded:
                // A failed run's row keeps its reason after its cleanup.
                if ticket.state != .failed { closeCloudPreparationRow(episodeID) }
            case .failed(let code):
                if ticket.state == .failed {
                    setCloudPrepareRowState(
                        .failed(WiltedCloudPrepareFailureText.text(for: code)), for: episodeID)
                }
            case .starting, .running, .downloading, .saving, .waitingForLimit:
                break
            }
            return
        }
        let now = Timestamp(cloudPrepareNowOverride?() ?? Date())
        switch state {
        case .waitingForLimit:
            cloudPreparationOpenRequestIDs[episodeID] = requestID
            setCloudPrepareRowState(
                .preparing(stage: WiltedCloudPrepareStageText.waitingForLimit), for: episodeID)
        case .starting:
            cloudPreparationOpenRequestIDs[episodeID] = requestID
            setCloudPrepareRowState(
                .preparing(stage: WiltedCloudPrepareStageText.starting), for: episodeID)
        case .running(let stage):
            cloudPreparationOpenRequestIDs[episodeID] = requestID
            setCloudPrepareRowState(
                .preparing(stage: WiltedCloudPrepareStageText.text(for: stage)), for: episodeID)
        case .downloading:
            cloudPreparationOpenRequestIDs[episodeID] = requestID
            setCloudPrepareRowState(
                .preparing(stage: WiltedCloudPrepareStageText.collecting), for: episodeID)
        case .saving:
            cloudPreparationOpenRequestIDs[episodeID] = requestID
            setCloudPrepareRowState(
                .preparing(stage: WiltedCloudPrepareStageText.saving), for: episodeID)
        case .ready:
            closeCloudPreparationRow(episodeID)
        case .failed(let code):
            let text = WiltedCloudPrepareFailureText.text(for: code)
            cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
            setCloudPrepareRowState(.failed(text), for: episodeID)
            // An unreadable spending record says nothing about the run: keep the request.
            if code != "ledgerUnavailable" {
                _ = try? await store.applyWorkTicketTransition(
                    kind: .podcastPreparation, subjectID: episodeID,
                    requestSequence: ticket.requestSequence, to: .failed,
                    failureKind: PodcastDownloadFailureKind.retryable.rawValue,
                    lastFailureMessage: text, at: now)
            }
        case .discarded:
            cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
            setCloudPrepareRowState(.notPrepared, for: episodeID)
            _ = try? await store.applyWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episodeID,
                requestSequence: ticket.requestSequence, to: .cancelled, at: now)
        }
    }

    private func closeCloudPreparationRow(_ episodeID: String) {
        cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
        clearCloudPrepareRowState(for: episodeID)
        updateEpisode(episodeID) {
            if case let .preparing(stage) = $0.preparationState,
               WiltedCloudPrepareStageText.allRowStages.contains(stage) {
                $0.preparationState = .notPrepared
            }
        }
    }

    // MARK: Reloads keep the state

    /// Carries the tracker-owned state onto loaded rows before any async rebuild.
    nonisolated static func applyingCloudPreparationStates(
        to loaded: [WiltedMacEpisode], states: [String: WiltedMacCloudPrepareRowState]
    ) -> [WiltedMacEpisode] {
        guard !states.isEmpty else { return loaded }
        return loaded.map { episode in
            guard let state = states[episode.id] else { return episode }
            var value = episode
            switch state {
            case .preparing(let stage): value.preparationState = .preparing(stage: stage)
            case .failed(let text): value.preparationState = .failed(text)
            case .notPrepared: value.preparationState = .notPrepared
            }
            return value
        }
    }

    /// After a library load, rebuild marked row states from the ledger's open
    /// entries and the store's marked tickets, then apply them to the rows.
    /// A failed read keeps what the rows already show.
    func refreshCloudPreparationRowStates() async {
        guard !isClosingTemporaryState, let store else { return }
        let ledger = WiltedCloudSpendLedger(directory: libraryURL.deletingLastPathComponent())
        let generation = cloudPreparationRowGeneration
        let entries: [WiltedCloudSpendEntry]
        let marked: [(episodeID: ItemID, requestID: String, ticket: WorkTicket)]
        let tickets: [WorkTicket]
        do {
            marked = try await store.cloudRequestTickets()
            tickets = try await store.workTickets()
            entries = try await ledger.entries(now: cloudPrepareNowOverride?() ?? Date())
        } catch { return }
        if cloudKeep.resumeIsOwed {
            cloudKeep.resumeIsOwed = false
            trackCloudPreparationOperation { [weak self] in await self?.resumeCloudPreparationTickets() }
        }
        // A report landed while reading: it is newer than what was read.
        guard generation == cloudPreparationRowGeneration, !isClosingTemporaryState else { return }
        var states = cloudPreparationRowStates
        var open: [String: String] = [:]
        let markedIDs = Set(marked.map(\.episodeID.rawValue))
        let preparations = Dictionary(
            tickets.filter { $0.kind == .podcastPreparation }.map { ($0.subjectID, $0) },
            uniquingKeysWith: { first, _ in first })
        // Without a live mark only a failure stays, and only until newer work replaces its ticket.
        for (episodeID, state) in states where !markedIDs.contains(episodeID) {
            if case .failed = state {
                guard let ticket = preparations[episodeID] else { continue }
                if ticket.state == .failed, ticket.hasCloudPreparationMark { continue }
            }
            states[episodeID] = nil
        }
        for item in marked {
            let episodeID = item.episodeID.rawValue
            let entry = entries.first {
                $0.isPrepare && ($0.requestID == item.requestID || $0.restartPending == item.requestID)
            }
            if let entry {
                if let failure = entry.failure, entry.failing == nil, entry.restartPending == nil {
                    states[episodeID] = .failed(WiltedCloudPrepareFailureText.text(for: failure))
                } else if entry.discard == true {
                    states[episodeID] = .notPrepared
                } else if states[episodeID] == nil {
                    let stage = entry.startState == "reserved" || entry.startState == "uncertain"
                        ? WiltedCloudPrepareStageText.starting : WiltedCloudPrepareStageText.fallback
                    states[episodeID] = .preparing(stage: stage)
                }
            }
            // Only a run under way owns the row. A saved ticket nobody started keeps its Prepare button.
            if case .preparing? = states[episodeID] { open[episodeID] = item.requestID }
        }
        for ticket in preparations.values where ticket.state == .failed && ticket.hasCloudPreparationMark
            && podcastPreparationTasks[ticket.subjectID] == nil {
            let episodeID = ticket.subjectID
            if states[episodeID] == nil {
                states[episodeID] = .failed(
                    ticket.lastFailureMessage ?? WiltedCloudPrepareFailureText.fallback)
            }
        }
        cloudPreparationRowStates = states
        cloudPreparationOpenRequestIDs = open
        for episode in episodes {
            guard let state = states[episode.id] else { continue }
            switch state {
            case .preparing(let stage):
                if episode.preparationState != .preparing(stage: stage) {
                    updateEpisode(episode.id) { $0.preparationState = .preparing(stage: stage) }
                }
            case .failed(let text):
                if episode.preparationState != .failed(text) {
                    updateEpisode(episode.id) { $0.preparationState = .failed(text) }
                }
                preparationFailureCauses[episode.id] = text
            case .notPrepared:
                if episode.preparationState != .notPrepared {
                    updateEpisode(episode.id) { $0.preparationState = .notPrepared }
                }
            }
        }
    }

    func scheduleCloudPreparationRowRefreshAfterLoad() {
        guard store != nil, !isClosingTemporaryState else { return }
        cloudPrepareReloadTask?.cancel()
        cloudPrepareReloadTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.refreshCloudPreparationRowStates()
        }
    }

    // MARK: Shared preparation success refresh

    /// Reloads library rows and the derived preparation state after a run.
    /// Throws only when the library read fails.
    @discardableResult
    func reloadLibraryAfterPreparation(episodeID: String) async throws -> Bool {
        guard let store = self.store else { return false }
#if DEBUG
        if Self.libraryReloadFailureForTesting?() == true { throw CancellationError() }
#endif
        let values = try await loadLibrary(from: store)
        articles = values.articles
        let applied = applyEpisodes(values.episodes)
        if applied { providerEpisodeReplies = values.episodes.latestProviderReplies }
        subscriptions = values.subscriptions
        // The reload carries this episode's prior preparation state back while
        // the run still owns the slot, so reapply the state it just derived.
        if let derived = values.episodes.first(where: { $0.id == episodeID })?.preparationState {
            updateEpisode(episodeID) { $0.preparationState = derived }
        }
        return applied
    }

    /// Refreshes what a finished preparation refreshes: library rows
    /// (including chapters), playback, and lifetime statistics. Returns false
    /// when the library could not be refreshed.
    @discardableResult
    func refreshAfterPreparedEpisode(episodeID: String, itemID: ItemID) async -> Bool {
        var refreshed = true
        do {
            _ = try await reloadLibraryAfterPreparation(episodeID: episodeID)
        } catch {
            refreshed = false
            Self.workTicketLog.warning(
                "library refresh after preparation failed: \(episodeID, privacy: .public) error=\(LogSafeError.describe(error), privacy: .public)"
            )
        }
        await reloadPreparedPlayback(episodeID, itemID: itemID)
        await refreshLifetimeStatistics()
        return refreshed
    }

    // MARK: Saved preparation after a download lands

    /// Runs the saved policy of a ticket that waited for its download (hand-over,
    /// explicit Prepare or On this Mac conversion). False for every other ticket.
    func runSavedPreparationAfterDownload(for episode: WiltedMacEpisode) async -> Bool {
        guard let store,
              let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episode.id)
        else { return false }
        // The audio is here, so a Google run for the same episode is no longer needed.
        if await discardCloudPreparationIfMarked(for: episode.id, store: store) {
            adoptAdmittedPreparation(
                sequence: nextPreparationSequence(after: ticket.requestSequence), for: episode.id)
            return false
        }
        guard ticket.state == .pending || ticket.state == .deferred,
              let data = ticket.policySnapshot,
              let snapshot = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: data),
              let route = snapshot.keptRoute, snapshot.cloudRequest == nil else { return false }
        // A flagged lookalike waits for the owner; its saved route stays.
        guard !automaticWorkIsHeld(episode.id) else { return true }
        let settings = automationSettings
        let processing = ticket.processingPolicy
            .flatMap { try? JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: $0) }
            ?? .immediate
        adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
        // A Cloud policy that now runs locally respects today's Off-peak window.
        let nowLocal = snapshot.transcriptionModel == .cloud && !settings.transcriptionModel.isCloud
        let window = processing.isOffPeak ? processing
            : nowLocal && settings.processingPolicy.isOffPeak ? settings.processingPolicy : nil
        if let window {
            await parkSavedLocalPreparation(
                episode: episode, ticket: ticket, policy: snapshot, processing: window,
                reason: route == .limitTakeover ? "Cloud limit reached. Queued for off-peak on this Mac." : nil)
        } else {
            if route == .limitTakeover { showCloudLimitTakeoverStatus(for: episode, preservesReady: false) }
            _ = prepareEpisode(
                episode, policySnapshot: snapshot, automatic: true,
                processingPolicy: processing, at: Date())
        }
        return true
    }
    /// Parks a saved local preparation ticket for the next Off-peak window.
    func parkSavedLocalPreparation(
        episode: WiltedMacEpisode, ticket: WorkTicket,
        policy: PodcastPreparationPolicySnapshot, processing: WiltedAutomationProcessingPolicy,
        reason: String?
    ) async {
        let date = Date()
        guard let data = try? JSONEncoder().encode(policy) else { return }
        let processingData = Self.encodeOffPeakProcessingPolicy(processing, admittedAt: date)
        let sequence = nextPreparationSequence(after: ticket.requestSequence)
        guard let parked = await recordWorkTicketTransition(
            kind: .podcastPreparation, subjectID: episode.id, requestSequence: sequence,
            state: .pending, policySnapshot: data, processingPolicy: processingData,
            admitting: true, at: date) else { return }
        adoptAdmittedPreparation(sequence: sequence, for: episode.id)
        parkAdmittedPreparation(episode, ticket: parked, processing: processing, snapshot: policy)
        if let reason { podcastOperationMessage = "\(episode.title): \(reason)" }
    }
}
