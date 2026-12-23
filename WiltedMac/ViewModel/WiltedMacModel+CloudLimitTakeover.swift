import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

/// When settled 30-day Google Cloud spending plus a run's worst case passes the
/// limit, this Mac takes over that episode with the last local model under the
/// owner's real schedule. When only open reservations are in the way, the run
/// waits and retries once an entry settles.
extension WiltedMacModel {
    /// What a Larder row says while this Mac is preparing an episode after the
    /// 30-day Google Cloud spending limit was reached.
    nonisolated static let cloudLimitTakeoverStage = "Preparing on this Mac: Cloud limit reached"

    /// Slot in `preparationRetryTimers` for the settlement watcher so `close()`
    /// and teardown cancel it with every other timer.
    nonisolated static let cloudLimitBusyWatcherKey = "cloud-limit-busy-watch"

    /// Whether this episode is deferred for Off-peak because the 30-day Cloud
    /// limit was reached and this Mac took it over.
    func isDeferredCloudLimitTakeover(_ episodeID: String) -> Bool {
#if canImport(WiltedProducer)
        deferredAutomaticPreparations.contains {
            $0.episodeID == episodeID && $0.policySnapshot.isCloudLimitTakeover
        }
#else
        false
#endif
    }
}

#if canImport(WiltedProducer)
extension WiltedMacModel {
    enum CloudLimitTakeoverAction {
        case runLocallyNow(PodcastPreparationPolicySnapshot)
        case deferredForOffPeak
    }

    enum CloudSpendAdmissionStep {
        case proceed(policy: PodcastPreparationPolicySnapshot, reservation: WiltedCloudSpendReservation?,
                     location: WiltedWindowRecord.Location?)
        case parked
    }

    /// Runs `admitCloudSpend` for a foreground preparation and handles both
    /// 30-day refusals (`limitReached` local takeover and `limitBusy` wait),
    /// releasing `cloudJobLock` and leaving `cloudPreparationEpisodes` before
    /// any local work or wait. Fail-closed errors rethrow unchanged.
    func admitOrHandleForegroundCloudSpend(
        policy: PodcastPreparationPolicySnapshot,
        admittedPolicy: PodcastPreparationPolicySnapshot,
        admittedPolicyData: Data?,
        admittedProcessingData: Data?,
        processingPolicy: WiltedAutomationProcessingPolicy?,
        episode: WiltedMacEpisode,
        again: PodcastPrepareAgainCandidate?,
        keepsReady: Bool,
        automatic: Bool,
        scheduledAt: Date?,
        cloudJobLock: inout WiltedCloudJobLock?,
        windowRecord: WiltedOffPeakEpisodeRecord
    ) async throws -> CloudSpendAdmissionStep {
        let preservesReady = again != nil || keepsReady
        let location: WiltedWindowRecord.Location? =
            (policy.unrecognizedTranscriptionModel == nil && policy.transcriptionModel != .cloud) ? .local : nil
        do {
            let reservation = try await admitCloudSpend(
                policy: policy, episode: episode, opening: nil, holdsJobLock: cloudJobLock != nil)
            return .proceed(
                policy: policy, reservation: reservation, location: reservation != nil ? .cloud : location)
        } catch let refusal as WiltedCloudSpendRefusal where refusal.kind == .limitReached {
            cloudJobLock?.release(); cloudJobLock = nil
            cloudPreparationEpisodes.remove(episode.id)
            switch await handleForegroundCloudLimitReached(
                episode: episode, admittedPolicy: admittedPolicy,
                automatic: automatic, preservesReady: preservesReady,
                scheduledAt: scheduledAt, windowRecord: windowRecord) {
            case let .runLocallyNow(localPolicy):
                return .proceed(policy: localPolicy, reservation: nil, location: .local)
            case .deferredForOffPeak:
                return .parked
            }
        } catch let refusal as WiltedCloudSpendRefusal where refusal.kind == .limitBusy {
            cloudJobLock?.release(); cloudJobLock = nil
            cloudPreparationEpisodes.remove(episode.id)
            await handleForegroundCloudLimitBusy(
                episode: episode, admittedPolicy: admittedPolicy,
                admittedPolicyData: admittedPolicyData, admittedProcessingData: admittedProcessingData,
                processingPolicy: processingPolicy, again: again, keepsReady: keepsReady,
                automatic: automatic, scheduledAt: scheduledAt, windowRecord: windowRecord)
            return .parked
        }
    }

    struct CloudLimitBusyWaiter {
        let episodeID: String
        let requestSequence: Int
        let policySnapshot: PodcastPreparationPolicySnapshot
        let again: PodcastPrepareAgainCandidate?
        let keepsReady: Bool
        let automatic: Bool
        let processingPolicy: WiltedAutomationProcessingPolicy?
        let scheduledAt: Date?
    }

    /// Resolves the local transcription model this Mac uses when taking over
    /// from Google Cloud: `lastLocalTranscriptionModel`, falling back to
    /// Parakeet without overwriting the remembered choice when Cohere is
    /// unavailable.
    func resolveLocalTakeoverModel() async -> WiltedAutomationTranscriptionModel {
        let remembered = lastLocalTranscriptionModel
        guard remembered == .cohere2BQ4 else { return .parakeet }
        let state = await managedAssets.refreshCohereForSelection()
        return state == .installed ? .cohere2BQ4 : .parakeet
    }

    /// Synchronous fallback for `runPolicy` when a caller did not pre-resolve
    /// Cohere availability asynchronously.
    func cachedLocalTakeoverModel() -> WiltedAutomationTranscriptionModel {
        let remembered = lastLocalTranscriptionModel
        guard remembered == .cohere2BQ4 else { return .parakeet }
        return managedAssets.cohereInventoryState == .installed ? .cohere2BQ4 : .parakeet
    }

    /// Marks an active local takeover row so the Larder shows why this Mac is
    /// preparing the episode while Google Cloud is selected.
    func showCloudLimitTakeoverStatus(for episode: WiltedMacEpisode, preservesReady: Bool) {
        podcastOperationMessage = "\(episode.title): \(Self.cloudLimitTakeoverStage)"
        guard !preservesReady else { return }
        updateEpisode(episode.id) { $0.preparationState = .preparing(stage: Self.cloudLimitTakeoverStage) }
        if let projected = projectedProcessorRuns[episode.id], projected.outcome == .running {
            let updated = WiltedMacProcessorRun(
                id: projected.id, itemID: projected.itemID, isPodcast: projected.isPodcast,
                title: projected.title, source: projected.source, stage: projected.stage,
                detail: Self.cloudLimitTakeoverStage, narrative: Self.cloudLimitTakeoverStage,
                fraction: projected.fraction, outcome: .running, updatedAt: Date(),
                events: projected.events, timeline: projected.timeline
            )
            projectedProcessorRuns[episode.id] = updated
            if let index = processorRuns.firstIndex(where: {
                $0 == projected || ($0.isPodcast && $0.itemID == episode.id)
            }) {
                processorRuns[index] = updated
            }
        }
    }

    /// Resolves a foreground Cloud run whose 30-day settled spending limit was
    /// reached. Under Off-peak for an automatic episode, saves a durable ticket
    /// carrying `cloudLimitTakeover = true` for the next window; under
    /// Immediate, Manual, manual Prepare or Prepare Again, runs locally at once.
    func handleForegroundCloudLimitReached(
        episode: WiltedMacEpisode,
        admittedPolicy: PodcastPreparationPolicySnapshot,
        automatic: Bool,
        preservesReady: Bool,
        scheduledAt: Date?,
        windowRecord: WiltedOffPeakEpisodeRecord
    ) async -> CloudLimitTakeoverAction {
        let settings = automationSettings
        let takeoverModel = await resolveLocalTakeoverModel()
        let localPolicy = admittedPolicy.resolvedForRun(
            transcriptionModel: takeoverModel.podcastModel,
            precision: settings.transcriptionPrecision.podcastPrecision,
            cloudTranscription: nil,
            cloudLimitTakeover: true
        )
        if automatic, !preservesReady, settings.processingPolicy.isOffPeak {
            let takeoverDate = scheduledAt ?? Date()
            let takeoverSequence = reservePreparationRequest(for: episode.id)
            let policyData = try? JSONEncoder().encode(localPolicy)
            let processingData = Self.encodeOffPeakProcessingPolicy(
                settings.processingPolicy, admittedAt: takeoverDate)
            if let ticket = await recordWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episode.id,
                requestSequence: takeoverSequence, state: .pending,
                policySnapshot: policyData, processingPolicy: processingData,
                admitting: true, at: takeoverDate
            ) {
                parkAdmittedPreparation(
                    episode, ticket: ticket, processing: settings.processingPolicy, snapshot: localPolicy)
                podcastOperationMessage = "\(episode.title): Cloud limit reached. Queued for off-peak on this Mac."
                await windowRecord.finish(.skipped, reason: "cloud-limit-takeover-off-peak", finishedAt: Date())
                return .deferredForOffPeak
            }
        }
        showCloudLimitTakeoverStatus(for: episode, preservesReady: preservesReady)
        return .runLocallyNow(localPolicy)
    }

    /// Parks a foreground Cloud run when only open reservations block it under
    /// the 30-day limit, and watches the spend ledger so it retries as soon as
    /// an entry settles.
    func handleForegroundCloudLimitBusy(
        episode: WiltedMacEpisode,
        admittedPolicy: PodcastPreparationPolicySnapshot,
        admittedPolicyData: Data?,
        admittedProcessingData: Data?,
        processingPolicy: WiltedAutomationProcessingPolicy?,
        again: PodcastPrepareAgainCandidate?,
        keepsReady: Bool,
        automatic: Bool,
        scheduledAt: Date?,
        windowRecord: WiltedOffPeakEpisodeRecord
    ) async {
        let preservesReady = again != nil || keepsReady
        let retrySequence = reservePreparationRequest(for: episode.id)
        let parkedTicket = await recordWorkTicketTransition(
            kind: .podcastPreparation, subjectID: episode.id,
            requestSequence: retrySequence, state: .pending,
            policySnapshot: admittedPolicyData, processingPolicy: admittedProcessingData,
            admitting: true, at: scheduledAt ?? Date()
        )
        if !preservesReady, let parkedTicket {
            parkAdmittedPreparation(
                episode, ticket: parkedTicket, processing: processingPolicy ?? .immediate,
                snapshot: admittedPolicy)
            // Keep the automation ticker from spin-retrying while we wait for settlement.
            if let index = deferredAutomaticPreparations.firstIndex(where: { $0.episodeID == episode.id }) {
                deferredAutomaticPreparations[index].notBefore = Date().addingTimeInterval(300)
            }
        } else if preservesReady {
            prepareAgainRows[episode.id] = WiltedMacPrepareAgainRow(
                phase: .waiting, restoringFullEpisode: again != nil && !admittedPolicy.removeAds)
        }
        let waiter = CloudLimitBusyWaiter(
            episodeID: episode.id, requestSequence: retrySequence,
            policySnapshot: admittedPolicy, again: again, keepsReady: keepsReady,
            automatic: automatic, processingPolicy: processingPolicy, scheduledAt: scheduledAt
        )
        cloudLimitBusyWaiters.removeAll { $0.episodeID == episode.id }
        cloudLimitBusyWaiters.append(waiter)
        podcastOperationMessage = "\(episode.title): waiting for another Cloud job to settle."
        await windowRecord.finish(.skipped, reason: "cloud-limit-busy", finishedAt: Date())
        armCloudSpendSettlementWatch()
    }

    func isWaitingForCloudLimitSettlement(_ episodeID: String) -> Bool {
        cloudLimitBusyWaiters.contains { $0.episodeID == episodeID }
    }

    /// Cancels a run parked on `limitBusy`. Returns true when it owned a
    /// Prepare Again waiter that had no `deferredAutomaticPreparations` entry.
    @discardableResult
    func cancelCloudLimitBusyWaiter(_ episodeID: String) -> Bool {
        guard let index = cloudLimitBusyWaiters.firstIndex(where: { $0.episodeID == episodeID }) else { return false }
        let waiter = cloudLimitBusyWaiters.remove(at: index)
        if cloudLimitBusyWaiters.isEmpty {
            preparationRetryTimers[Self.cloudLimitBusyWatcherKey]?.cancel()
            preparationRetryTimers[Self.cloudLimitBusyWatcherKey] = nil
        }
        let preservesReady = waiter.again != nil || waiter.keepsReady
        guard preservesReady else { return false }
        prepareAgainRows[episodeID] = nil
        markPreparationCancelled(episodeID, again: true)
        Task { [weak self] in
            await self?.recordWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episodeID,
                requestSequence: waiter.requestSequence, state: .cancelled)
        }
        return true
    }

    /// Watches for spend settlements in this model's state directory while any
    /// episode waits on `limitBusy`, retrying as soon as an entry settles.
    func armCloudSpendSettlementWatch() {
        let key = Self.cloudLimitBusyWatcherKey
        guard !isClosingTemporaryState, preparationRetryTimers[key] == nil, !cloudLimitBusyWaiters.isEmpty else { return }
        let directoryPath = libraryURL.deletingLastPathComponent().standardizedFileURL.path
        preparationRetryTimers[key] = Task { [weak self] in
            let (events, continuation) = AsyncStream<Void>.makeStream()
            let observer = NotificationCenter.default.addObserver(
                forName: WiltedCloudSpendLedger.didSettleNotification, object: nil, queue: nil
            ) { notification in
                if (notification.userInfo?["directory"] as? String) == directoryPath {
                    continuation.yield(())
                }
            }
            // Catches what posts no notification: a changed limit, a changed
            // setting, or spending that aged out of the 30 days.
            let fallback = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { break }
                    continuation.yield(())
                }
            }
            defer {
                fallback.cancel()
                NotificationCenter.default.removeObserver(observer)
                continuation.finish()
                // A cancelled watcher may already have a successor in its slot.
                if !Task.isCancelled { self?.preparationRetryTimers[key] = nil }
            }
            // The model is held only while a check runs, never while waiting for one.
            continuation.yield(())
            for await _ in events {
                guard !Task.isCancelled, let self, !self.isClosingTemporaryState else { break }
                await self.retryCloudLimitBusyWaiters()
                if self.cloudLimitBusyWaiters.isEmpty { break }
            }
        }
    }

    /// Re-checks every episode waiting on `limitBusy` and dispatches any that
    /// now fit on Cloud, crossed the settled limit, or saw settings leave Cloud.
    func retryCloudLimitBusyWaiters() async {
        guard !isClosingTemporaryState else { return }
        let current = cloudLimitBusyWaiters.sorted { $0.requestSequence < $1.requestSequence }
        guard !current.isEmpty else { return }
        let settings = Self.loadAutomationSettings(from: preferences)
        let caps = settings.cloudSpendCaps
        let totals = try? await WiltedCloudSpendLedger(directory: libraryURL.deletingLastPathComponent()).totals()
        for waiter in current {
            guard !isClosingTemporaryState else { return }
            if podcastPreparationTasks[waiter.episodeID] != nil { continue }
            let preservesReady = waiter.again != nil || waiter.keepsReady
            guard !isWithdrawnDeferredPreparation(waiter.episodeID, sequence: waiter.requestSequence),
                  let episode = episodes.first(where: { $0.id == waiter.episodeID }),
                  !hiddenEpisodeIDs.contains(episode.id), episode.removalKind == nil, episode.retiredAt == nil,
                  episode.downloadState == .completed,
                  preservesReady || !episode.preparationState.isPrepared else {
                removeCloudLimitBusyWaiter(waiter.episodeID)
                continue
            }
            if waiter.automatic, automaticWorkIsHeld(episode.id) { continue }
            let ready: Bool
            if !settings.transcriptionModel.isCloud {
                ready = true
            } else if let totals {
                let worstCase = WiltedCloudPricing.worstCaseUSD(
                    duration: episode.sourceDurationSeconds ?? episode.durationSeconds)
                ready = totals.rolling + worstCase <= caps.perThirtyDaysUSD + 1e-9
                    || totals.settled + worstCase > caps.perThirtyDaysUSD + 1e-9
            } else {
                // Unreadable ledger: wake up so admission fails closed.
                ready = true
            }
            guard ready else { continue }
            removeCloudLimitBusyWaiter(waiter.episodeID)
            if waiter.automatic, !preservesReady, !settings.transcriptionModel.isCloud,
               settings.processingPolicy.isOffPeak {
                // Back on this Mac, automatic work waits for the Off-peak window again.
                // Dropping the old sequence makes the new admission write its own ticket.
                removeDeferredAutomaticPreparation(waiter.episodeID)
                preparationRequestSequences[waiter.episodeID] = nil
                admitAutomaticPreparation(for: episode, at: Date())
                continue
            }
            adoptAdmittedPreparation(sequence: waiter.requestSequence, for: waiter.episodeID)
            removeDeferredAutomaticPreparation(waiter.episodeID, leaveQueue: false, preservePreference: true)
            _ = prepareEpisode(
                episode, policySnapshot: waiter.policySnapshot, again: waiter.again,
                keepsReady: waiter.keepsReady, automatic: waiter.automatic,
                processingPolicy: waiter.processingPolicy, at: waiter.scheduledAt
            )
        }
    }

    private func removeCloudLimitBusyWaiter(_ episodeID: String) {
        cloudLimitBusyWaiters.removeAll { $0.episodeID == episodeID }
    }
}
#endif
