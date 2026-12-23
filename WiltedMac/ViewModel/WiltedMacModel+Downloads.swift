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
    /// Distinguishes "someone else already holds this download's claim" from
    /// genuine cancellation, so `withRetries`/`drain` skip just this episode
    /// instead of reading it as the whole automation pass stopping.
    private struct PodcastClaimAlreadyHeld: Error, WiltedAutomationNonRetryable {}
    private struct PodcastInterruptedAttemptsExhausted: Error, WiltedAutomationNonRetryable {}

    /// Starts one episode's download.
    ///
    /// `alreadyClaimed` is automation saying it holds the store claim already.
    /// `automatic` marks work no one asked for just now (a setting, a feed
    /// switch, recovery, a policy download after Keep): it leaves a
    /// possible-duplicate flag alone, both here and at the store's claim.
    /// Every other caller takes the claim here, because the in-memory task table
    /// below only knows about this process: a claim an earlier launch made, or
    /// one automation took a moment ago, is invisible to it, and the download
    /// coordinator writes its queued record unconditionally. Without the claim
    /// the same episode transfers twice.
    func downloadEpisode(_ episode: WiltedMacEpisode, alreadyClaimed: Bool = false,
                         ignoringExisting: Bool = false, automaticRecovery: Bool = false,
                         automatic: Bool = false) {
#if canImport(WiltedProducer)
        if isCloudLarderEpisode(episode.id) {
            downloadCloudEpisode(episode)
            return
        }
        if hasActiveCloudPreparation(episode.id) {
            podcastOperationMessage = "Google is preparing this episode."
            return
        }
        guard !isClosingTemporaryState, podcastDownloadTasks[episode.id] == nil,
              let coordinator = podcastDownloadCoordinator,
              let itemID = try? ItemID(rawValue: episode.id) else { return }
        if automatic, automaticWorkIsHeld(episode.id) { return }
        // The download is the request: its place in the preparation line is
        // taken now, so a later download that finishes first still queues
        // behind it.
        // The number is reserved now, so the click keeps its place in line;
        // the durable ticket is written below only if the feed allows
        // automatic preparation. A request an admission already holds is kept.
        let reservedPreparation = preparationRequestSequences[episode.id] == nil
            ? reservePreparationRequest(for: episode.id) : nil
        // A distinct ticket from the preparation one above -- downloads are
        // not ordered against each other (`registerPreparationRequest`'s
        // number is for the preparation gate only), so this one's sequence
        // is whatever the store allocates next.
        Task { [weak self] in
            await self?.recordWorkTicketTransition(
                kind: .podcastDownload, subjectID: episode.id, state: .pending
            )
        }
        updateEpisode(episode.id) { $0.downloadState = .queued }
        podcastOperationMessage = "Queued \(episode.title) for download."
        let progressThrottle = WiltedMacDownloadProgressThrottle()
        podcastDownloadTasks[episode.id] = Task { [weak self] in
            guard let self else { throw CancellationError() }
            // One place to clear the task-table entry, run on every exit
            // (return or throw) rather than duplicated in each branch below.
            defer {
                self.podcastDownloadTasks[episode.id] = nil
                self.clearDownloadTerminationInterruption(episode.id)
            }
            if let reservedPreparation {
                await self.settleReservedPreparation(reservedPreparation, for: episode)
            }
            // Fixture rows are published immediately for a responsive launch,
            // while their store records are installed asynchronously. Wait for
            // that install before exercising the real coordinator so a fast UI
            // retry cannot race the episode lookup and fail a second time.
            if self.fixtureMode {
                await self.fixturePodcastInstallTask?.value
            }
            guard let store = self.store else { throw CancellationError() }
            let prior = try await store.workTicket(kind: .podcastDownload, subjectID: episode.id)
            let ownedTicket: WorkTicket
            if !alreadyClaimed, !automaticRecovery,
               let prior, prior.failureKind == WorkTicketFailure.interrupted.rawValue {
                guard let admitted = try await store.beginManualInterruptedPodcastDownload(
                    subjectID: episode.id, requestSequence: prior.requestSequence,
                    attemptCount: prior.attemptCount, at: Timestamp(Date())
                ) else { throw PodcastClaimAlreadyHeld() }
                ownedTicket = admitted
            } else {
                let isInterruptedReplay = prior?.failureKind == WorkTicketFailure.interrupted.rawValue
                    && (prior?.state == .pending || prior?.state == .failed)
                // Validate exhaustion before taking a fresh queued-row claim.
                if isInterruptedReplay, (prior?.attemptCount ?? 0) >= 3 {
                    throw PodcastInterruptedAttemptsExhausted()
                }
                if isInterruptedReplay, let prior {
                    guard let admitted = try await store.beginInterruptedPodcastDownloadAttempt(
                        subjectID: episode.id, requestSequence: prior.requestSequence,
                        attemptCount: prior.attemptCount, claimingDownload: !alreadyClaimed,
                        at: Timestamp(Date())
                    ) else { throw PodcastClaimAlreadyHeld() }
                    ownedTicket = admitted
                } else {
                    if !alreadyClaimed {
                        let won = await self.claimDownload(itemID, automatic: automatic)
                        guard won else {
                            self.podcastOperationMessage = "\(episode.title) is already downloading."
                            self.updateEpisode(episode.id) { $0.downloadState = .notDownloaded }
                            throw PodcastClaimAlreadyHeld()
                        }
                    }
                    // A deliberate retry is a newer request, not a repeat of
                    // the settled one: re-admitting with a fresh sequence lets
                    // a terminal ticket leave terminal and counts this attempt.
                    // The row's own sequence is adopted first when an
                    // interrupted replay's admission outran the model's mark.
                    if let current = try await store.workTicket(kind: .podcastDownload, subjectID: episode.id),
                       current.requestSequence > self.preparationRequestSequence {
                        self.preparationRequestSequence = current.requestSequence
                    }
                    await self.recordWorkTicketTransition(
                        kind: .podcastDownload, subjectID: episode.id,
                        requestSequence: self.nextPreparationRequestSequence(),
                        state: .running, admitting: true
                    )
                    guard let ticket = try await store.workTicket(kind: .podcastDownload, subjectID: episode.id)
                    else { throw CancellationError() }
                    ownedTicket = ticket
                }
            }
            do {
                let result = try await coordinator.download(
                    episodeID: itemID, ignoringExisting: ignoringExisting,
                    interruptedForTermination: { [weak self] in
                        await self?.downloadWasInterruptedForTermination(episode.id) == true
                    }
                ) { report in
                    // Every chunk reports; only what the window can render is sent on.
                    progressThrottle.submit(report) { progress in
                        Task { @MainActor [weak self] in
                            guard self?.updateActiveEpisodeDownload(
                                episode.id,
                                received: progress.bytesReceived,
                                expected: progress.expectedByteCount
                            ) == true else { return }
                            self?.podcastOperationMessage = "Downloading \(episode.title)…"
                        }
                    }
                }
                let resolvedFingerprint: String?
                if let fingerprint = self.pipelineFingerprint {
                    resolvedFingerprint = fingerprint
                } else {
                    resolvedFingerprint = await self.pipelineFingerprintResolution()
                }
                // Resolution can suspend while shutdown cancels this download.
                // Do not commit its checkpoint into a closing/replaced store.
                try Task.checkCancellation()
                guard !self.isClosingTemporaryState, self.store === store else {
                    throw CancellationError()
                }
                let recoveryCheckpointSaved: Bool
                do {
                    // The marker is durable, so an unresolved fingerprint must
                    // not write one: the sentinel would read as a different
                    // pipeline once a real fingerprint resolves. Leaving the
                    // forced marker in place is the same conservative outcome
                    // as a failed write below.
                    guard let fingerprint = resolvedFingerprint else {
                        throw WiltedMacUnresolvedFingerprint()
                    }
                    try await store.markForcedRedownloadCompleted(
                        for: itemID,
                        currentFingerprint: fingerprint
                    )
                    recoveryCheckpointSaved = true
                } catch {
                    // The verified download is still valid. Keeping the forced
                    // marker is conservative and lets a later launch retry;
                    // misreporting this as a failed transfer would be false.
                    Self.downloadLog.error(
                        "download recovery checkpoint not saved: \(self.episodeLogContext(episode.id, requestSequence: ownedTicket.requestSequence, attempt: ownedTicket.attemptCount), privacy: .public) cause=\(LogSafeError.describe(error), privacy: .public)"
                    )
                    recoveryCheckpointSaved = false
                }
                self.podcastOperationMessage = recoveryCheckpointSaved
                    ? "\(episode.title) is available offline."
                    : "\(episode.title) downloaded, but its preparation recovery checkpoint could not be saved."
                // Asked for before the library is reloaded, not after. The
                // reload reads the whole library and three downloads landing
                // together each run one, so preparation used to be requested
                // seconds after the transfer it follows -- and until it is
                // requested the row has no state to keep and nothing names it
                // as pending. It reports what it will do straight away, so the
                // reload below has something to preserve.
                await self.applyArrivalPreparationVerdict(for: episode)
                if automaticRecovery, recoveryCheckpointSaved {
                    await self.saveRecoveryDeferral(for: episode.id)
                }
                // The file has landed and its preparation is under way, so a
                // reload that fails from here leaves stale rows -- it does not
                // mean the download failed, and the catch below would say so.
                // The next reload picks the rows up.
                do {
                    let values = try await self.loadLibrary(from: store)
                    self.articles = values.articles
                    self.applyEpisodes(values.episodes)
                    self.subscriptions = values.subscriptions
                    self.dismissedEpisodes = try await self.loadDismissedEpisodes(from: store)
                } catch {
                    Self.downloadLog.error(
                        "download landed but the library reload failed: \(self.episodeLogContext(episode.id, requestSequence: ownedTicket.requestSequence, attempt: ownedTicket.attemptCount), privacy: .public) cause=\(LogSafeError.describe(error), privacy: .public)"
                    )
                }
                await self.recordWorkTicketTransition(
                    kind: .podcastDownload, subjectID: episode.id,
                    requestSequence: ownedTicket.requestSequence, state: .succeeded
                )
                return result
            } catch {
                let cancellation = error is CancellationError
                    || (error as? PodcastDownloadCoordinatorError) == .cancelled
                    || (error as? PodcastDownloadCoordinatorError) == .interrupted
                if cancellation, self.downloadWasInterruptedForTermination(episode.id) {
                    // Unlike ordinary best-effort ticket updates, a quit cannot
                    // succeed unless its interrupted disposition was saved.
                    let ticket = try await store.interruptPodcastDownloadForTermination(
                        subjectID: episode.id, requestSequence: ownedTicket.requestSequence,
                        attemptCount: ownedTicket.attemptCount, at: Timestamp(Date())
                    )
                    self.updateEpisode(episode.id) {
                        $0.downloadState = ticket?.state == .succeeded ? .completed : .failed
                    }
                    self.podcastOperationMessage = ticket?.state == .succeeded
                        ? "\(episode.title) is available offline." : "Download interrupted by quit."
                    throw PodcastDownloadCoordinatorError.interrupted
                }
                if cancellation {
                    self.updateEpisode(episode.id) { $0.downloadState = .cancelled }
                    self.podcastOperationMessage = "Download cancelled."
                    await self.recordWorkTicketTransition(
                        kind: .podcastDownload, subjectID: episode.id,
                        requestSequence: ownedTicket.requestSequence, state: .cancelled
                    )
                    throw PodcastDownloadCoordinatorError.cancelled
                }
                self.updateEpisode(episode.id) { $0.downloadState = .failed }
                self.podcastOperationMessage = Self.downloadFailureMessage(for: error)
                // This is the across-attempt seam: `withRetries` (unchanged,
                // in `WiltedAutomationCoordinator`) retries a `.retryable`
                // failure in-process up to its own bound before this throw
                // ever escapes back out to it; a `.terminal` one is wrapped
                // non-retryable one call up, in `startClaimedDownload`, so
                // `withRetries` never sees it twice. Either way, by the time
                // this catch runs the ticket is the durable record of that
                // attempt's outcome, independent of whether automation or a
                // deliberate click made it.
                let failureKind = (error as? PodcastDownloadCoordinatorError)?.failureKind ?? .retryable
                Self.downloadLog.error(
                    "download failed: \(self.episodeLogContext(episode.id, requestSequence: ownedTicket.requestSequence, attempt: ownedTicket.attemptCount), privacy: .public) state=\(ownedTicket.state.rawValue, privacy: .public) cause=\(LogSafeError.describe(error), privacy: .public)"
                )
                await self.recordWorkTicketTransition(
                    kind: .podcastDownload, subjectID: episode.id,
                    requestSequence: ownedTicket.requestSequence, state: .failed,
                    failureKind: ownedTicket.failureKind == WorkTicketFailure.interrupted.rawValue && failureKind == .retryable
                        ? WorkTicketFailure.interrupted.rawValue : failureKind.rawValue, lastFailureMessage: LogSafeError.describe(error)
                )
                throw error
            }
        }
#endif
    }

    /// Takes the store claim for a deliberate download, so a transfer already in
    /// flight -- from automation, or from a launch that ended mid-download --
    /// is not started a second time. A settled record does not block: retrying
    /// a failure from the row is exactly what that path is for.
#if canImport(WiltedProducer)
    /// True when feed policy or a possible-duplicate flag suppresses automatic
    /// preparation. Use global leaves processing policy in charge. Explicit
    /// Download and Prepare actions never pass through here.
    func automaticPreparationSuppressed(for episode: WiltedMacEpisode) async -> Bool {
        await automaticPreparationVerdict(for: episode) != .allowed
    }

    /// `suppressed` is a decision about this episode: a flag on it, or its feed's policy. `unknown`
    /// is a flag list that could not be read, which is nothing to go on about this episode. It
    /// blocks new automatic work like `suppressed`, but a caller that would give up waiting work
    /// must leave it alone.
    enum AutomaticPreparationVerdict { case allowed, suppressed, cloudHandbackHold, unknown }

    func automaticPreparationVerdict(for episode: WiltedMacEpisode) async -> AutomaticPreparationVerdict {
        if !fixtureMode {
            guard let store else { return .unknown }
            // The flag is read from the store each time.
            guard let held = await refreshPossibleDuplicateHolds(from: store) else { return .unknown }
            if held.contains(episode.id) { return .suppressed }
            guard let itemID = try? ItemID(rawValue: episode.id) else { return .unknown }
            guard let cloudImport = try? await store.cloudPreparationImportState(for: itemID) else {
                return .unknown
            }
            switch cloudImport {
            case .pending: return .cloudHandbackHold
            case .verified: return .suppressed
            case .none: break
            }
        }
        guard let store, let rawFeedID = episode.feedID,
              let feedID = try? ItemID(rawValue: rawFeedID) else { return .allowed }
        guard let policy = try? await store.feedAutomationPolicy(for: feedID) else { return .allowed }
        return EpisodeAdmissionService.suppressesAutomaticPreparation(policy) ? .suppressed : .allowed
    }

    /// Decides what a landed download's preparation does, from the flag list and the feed's policy.
    /// An unreadable flag list says nothing about this episode, so its waiting request is left in
    /// place, nothing new is admitted, and the episode is remembered so the ticker asks again.
    func applyArrivalPreparationVerdict(for episode: WiltedMacEpisode) async {
        // A hand-over, explicit Prepare, or converted Cloud Keep saved its
        // preparation policy on the pending ticket: use it before today's policy.
        if await runSavedPreparationAfterDownload(for: episode) { return }
        let verdict = await automaticPreparationVerdict(for: episode)
        if verdict == .unknown {
            arrivalPreparationsAwaitingFlagList.insert(episode.id)
            startArrivalFlagRetryTicker()
            return
        }
        arrivalPreparationsAwaitingFlagList.remove(episode.id)
        if verdict == .cloudHandbackHold {
            removeDeferredAutomaticPreparation(episode.id)
            if preparationRequestSequences[episode.id] != nil {
                withdrawPreparationRequest(for: episode.id)
            }
            updateEpisode(episode.id) {
                if case let .preparing(stage) = $0.preparationState,
                   stage == Self.preparationQueuedStage || stage == Self.startupRetryStage {
                    $0.preparationState = .notPrepared
                }
            }
            podcastOperationMessage = Self.cloudHandbackPrepareInstruction(episode.title)
            return
        }
        if verdict == .suppressed {
            // A feed-level Off is a hard stop, including for the global
            // prepare-everything override. Explicit Prepare never
            // passes through here.
            if preparationRequestSequences[episode.id] != nil {
                withdrawPreparationRequest(for: episode.id)
            }
        } else if automationSettings.prepareEverythingDownloaded,
                  podcastQueueIDs.contains(episode.id) {
            // The override prepares immediately, exactly as the group's
            // Prepare all does, and only for an episode waiting on the
            // Larder; with it off the processing policy's own plan
            // (including off-peak) still governs the arrival.
            prepareEpisode(episode, automatic: true)
        } else {
            admitAutomaticPreparation(for: episode, at: Date())
        }
    }

    /// Asks again for each landed download whose flag list could not be read. Called every tick.
    func retryArrivalPreparationsAwaitingFlagList() async {
        for id in arrivalPreparationsAwaitingFlagList.sorted() {
            guard !isClosingTemporaryState else { return }
            // Only a settled episode leaves the list: gone, removed, prepared or already preparing.
            guard let episode = episodes.first(where: { $0.id == id }), episode.removalKind == nil,
                  !episode.preparationState.isPrepared, podcastPreparationTasks[id] == nil else {
                arrivalPreparationsAwaitingFlagList.remove(id)
                continue
            }
            // The row may not show the landed download yet (the reload after arrival is still
            // running). That is not a reason to forget the episode: wait for the next tick.
            guard episode.downloadState == .completed else { continue }
            await applyArrivalPreparationVerdict(for: episode)
        }
    }

    /// Writes the pending preparation ticket for a number reserved by
    /// `downloadEpisode`, or releases the number when the feed forbids
    /// automatic preparation.
    private func settleReservedPreparation(_ reserved: Int, for episode: WiltedMacEpisode) async {
        var sequence = reserved
        if let store, let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episode.id),
           ticket.state == .pending {
            if ticket.keptPreparationRoute != nil {
                // The saved route already waits for this download.
                adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
                return
            }
            if await discardCloudPreparationIfMarked(for: episode.id, store: store) {
                sequence = nextPreparationSequence(after: ticket.requestSequence)
                adoptAdmittedPreparation(sequence: sequence, for: episode.id)
            }
        }
        if await automaticPreparationSuppressed(for: episode) {
            if preparationRequestSequences[episode.id] == sequence {
                preparationRequestSequences.removeValue(forKey: episode.id)
            }
            return
        }
        await recordWorkTicketTransition(
            kind: .podcastPreparation, subjectID: episode.id,
            requestSequence: sequence, state: .pending, admitting: true
        )
    }

    private func claimDownload(_ episodeID: ItemID, automatic: Bool) async -> Bool {
        guard let store else { return false }
        return (try? await store.claimPodcastDownload(
            episodeID: episodeID, scope: automatic ? .automaticNotInFlight : .notInFlight
        )) ?? false
    }
#endif

    /// One admitted job held outside the preparation gate until its saved
    /// deadline and processing window allow it to run.
    struct DeferredAutomaticPreparation: Codable, Equatable {
        let episodeID: String
        let processingPolicy: WiltedAutomationProcessingPolicy
        let policySnapshot: PodcastPreparationPolicySnapshot
        var admittedAt: Date? = nil
        var notBefore: Date? = nil
        var requestSequence: Int? = nil
        var startupRetry = false
        /// Parked because the speech service stayed down. Only the speech probe resumes it.
        var speechWait = false

        private enum CodingKeys: String, CodingKey {
            case episodeID, processingPolicy, policySnapshot, admittedAt, notBefore, requestSequence
        }
    }

    private struct DeferredAutomaticPreparationEnvelope: Codable {
        static let currentVersion = 1
        let version: Int
        let jobs: [DeferredAutomaticPreparation]
    }

    private static let deferredPreparationWithdrawalsKey = "wilted.preparation.deferredWithdrawals"

    static func deferredPreparationWithdrawals(from preferences: UserDefaults) -> [String: [Int]] {
        preferences.dictionary(forKey: deferredPreparationWithdrawalsKey) as? [String: [Int]] ?? [:]
    }

    func setDeferredPreparationWithdrawal(_ episodeID: String, sequence: Int, pending: Bool) {
        var withdrawals = Self.deferredPreparationWithdrawals(from: preferences)
        var sequences = withdrawals[episodeID, default: []]
        if pending {
            guard !sequences.contains(sequence) else { return }
            sequences.append(sequence)
        } else {
            guard let index = sequences.firstIndex(of: sequence) else { return }
            sequences.remove(at: index)
        }
        withdrawals[episodeID] = sequences.isEmpty ? nil : sequences
        preferences.set(withdrawals, forKey: Self.deferredPreparationWithdrawalsKey)
    }

    func hasDeferredPreparationWithdrawal(_ episodeID: String, sequence: Int?) -> Bool {
        guard let sequence else { return false }
        return Self.deferredPreparationWithdrawals(from: preferences)[episodeID]?.contains(sequence) == true
    }

    func clearWithdrawnPreparationPreference(_ episodeID: String, sequence: Int) {
        let saved = Self.loadDeferredAutomaticPreparations(from: preferences)
        let remaining = saved.filter { $0.episodeID != episodeID || $0.requestSequence != sequence }
        if remaining != saved { Self.persistDeferredAutomaticPreparations(remaining, to: preferences) }
    }

    static func loadDeferredAutomaticPreparations(
        from preferences: UserDefaults
    ) -> [DeferredAutomaticPreparation] {
        guard let data = preferences.data(forKey: deferredAutomaticPreparationsPreferenceKey),
              let envelope = try? JSONDecoder().decode(DeferredAutomaticPreparationEnvelope.self, from: data),
              envelope.version == DeferredAutomaticPreparationEnvelope.currentVersion else { return [] }
        var seen: Set<String> = []
        return envelope.jobs.filter { job in
            guard !job.episodeID.isEmpty,
                  case .offPeak = job.processingPolicy,
                  seen.insert(job.episodeID).inserted else { return false }
            return true
        }
    }

    static func persistDeferredAutomaticPreparations(
        _ jobs: [DeferredAutomaticPreparation], to preferences: UserDefaults
    ) {
        guard !jobs.isEmpty else {
            preferences.removeObject(forKey: Self.deferredAutomaticPreparationsPreferenceKey)
            return
        }
        let envelope = DeferredAutomaticPreparationEnvelope(
            version: DeferredAutomaticPreparationEnvelope.currentVersion,
            jobs: jobs
        )
        guard let data = try? JSONEncoder().encode(envelope) else { return }
        preferences.set(data, forKey: Self.deferredAutomaticPreparationsPreferenceKey)
    }

    /// Clears a preference only when its sequence has been saved or withdrawn.
    func clearPreparationPreference(for episodeID: String, through sequence: Int? = nil) {
        let jobs = Self.loadDeferredAutomaticPreparations(from: preferences)
        let remaining = jobs.filter { job in
            guard job.episodeID == episodeID else { return true }
            if let sequence, let saved = job.requestSequence { return saved > sequence }
            return false
        }
        if remaining != jobs { Self.persistDeferredAutomaticPreparations(remaining, to: preferences) }
    }

    /// Starts, defers, or skips preparation for an automatically downloaded
    /// episode. Manual preparation deliberately does not pass through here.
    func admitAutomaticPreparation(for episode: WiltedMacEpisode, at date: Date) {
        guard !automaticWorkIsHeld(episode.id) else {
            abandonAutomaticPreparation(for: episode.id)
            return
        }
        let settings = automationSettings
        let snapshot = Self.preparationPolicySnapshot(
            from: settings, feedID: episode.feedID, preferences: preferences,
            cloudConfigURL: cloudTranscriptionConfigURL)
        switch Self.effectiveAutomaticProcessing(
            policy: settings.processingPolicy, transcription: settings.transcriptionModel) {
        case .immediate:
            prepareEpisode(episode, policySnapshot: snapshot, automatic: true,
                           processingPolicy: .immediate, at: date)
        case .manual:
            break
        case .offPeak:
            guard !deferredAutomaticPreparations.contains(where: {
                $0.episodeID == episode.id && $0.requestSequence == preparationRequestSequences[episode.id]
            }) else { return }
            let sequence = preparationRequestSequences[episode.id] ?? registerPreparationRequest(
                for: episode.id, policySnapshot: try? JSONEncoder().encode(snapshot),
                processingPolicy: Self.encodeOffPeakProcessingPolicy(settings.processingPolicy, admittedAt: date),
                at: date
            )
            let job = DeferredAutomaticPreparation(
                episodeID: episode.id, processingPolicy: settings.processingPolicy,
                policySnapshot: snapshot, admittedAt: date, requestSequence: sequence
            )
            deferredAutomaticPreparations.append(job)
            let saved = Self.loadDeferredAutomaticPreparations(from: preferences)
            Self.persistDeferredAutomaticPreparations(saved.filter { $0.episodeID != episode.id } + [job],
                                                      to: preferences)
            preparationQueue.enter(WiltedMacWaitingPreparation(
                id: episode.id, title: episode.title, source: episode.feedTitle
            ))
            updateEpisode(episode.id) { $0.preparationState = .preparing(stage: Self.preparationQueuedStage) }
            podcastOperationMessage = "\(episode.title) is queued for off-peak preparation."
        }
    }

    /// Whether this episode is waiting for an off-peak window rather than
    /// being prepared right now.
    ///
    /// The two are indistinguishable from `preparationState` alone: a deferred
    /// job is stored as `.preparing(stage: "Queued")` so the row shows it is
    /// spoken for, which also makes `isRunning` true. A reader looking at a
    /// deferred row sees "Preparing…" and a Stop button for work that has not
    /// started and will not start for hours.
    func isDeferredForOffPeak(_ episodeID: String) -> Bool {
        deferredAutomaticPreparations.contains { job in
            guard job.episodeID == episodeID, case .offPeak = job.processingPolicy else { return false }
            return true
        }
    }

    /// Prepares a deferred episode now, overriding its off-peak window.
    ///
    /// The window is a default, not a rule: a listener who wants this episode
    /// on the walk they are about to take should not have to change a Settings
    /// policy and wait for the next re-evaluation. The stored policy snapshot
    /// is reused rather than re-read, so overriding one episode does not
    /// quietly re-policy it under settings edited since it was admitted.
    ///
    /// Returns false when the episode is not deferred or the gate refuses it,
    /// and in the refusal case the deferral is left in place so the off-peak
    /// pass still owns it.
    @discardableResult
    func prepareDeferredEpisodeNow(_ episode: WiltedMacEpisode) -> Bool {
        guard let deferred = deferredAutomaticPreparations.first(where: { $0.episodeID == episode.id })
        else { return false }
        guard podcastPreparationTasks[episode.id] == nil else { return false }
        preparationQueue.leave(episode.id)
        guard prepareEpisode(episode, policySnapshot: deferred.policySnapshot) else {
            preparationQueue.enter(WiltedMacWaitingPreparation(
                id: episode.id, title: episode.title, source: episode.feedTitle
            ))
            return false
        }
        removeDeferredAutomaticPreparation(episode.id, leaveQueue: false, preservePreference: true)
        return true
    }

    nonisolated static let startupRetryStage = "Couldn’t start. Will retry off-peak."

    func startupRetryHelp(for episodeID: String) -> String? {
        guard let job = deferredAutomaticPreparations.first(where: { $0.episodeID == episodeID && $0.startupRetry })
        else { return nil }
        guard let retryAt = job.notBefore else { return "The worker couldn’t start. Wilted will retry off-peak." }
        let time = retryAt.formatted(date: .abbreviated, time: .shortened)
        return "The worker couldn’t start. Wilted will retry off-peak, no earlier than \(time)."
    }

    /// Re-evaluates admitted jobs against their saved deadline and window.
    /// Later Settings edits do not affect the stored admission policy.
    func startEligibleAutomaticPreparations(at date: Date = Date()) {
        guard !isClosingTemporaryState else { return }
        // An unreadable flag list leaves waiting work in place; try to read it again.
        if possibleDuplicateHeldIDs == nil, !fixtureMode, let store {
            Task { [weak self] in _ = await self?.refreshPossibleDuplicateHolds(from: store) }
        }
        let eligible = deferredAutomaticPreparations.filter { deferred in
            !deferred.processingPolicy.isOffPeak && !deferred.speechWait
            && !hasActiveCloudPreparation(deferred.episodeID)
            && !isWaitingForCloudLimitSettlement(deferred.episodeID)
            && !hasDeferredPreparationWithdrawal(deferred.episodeID, sequence: deferred.requestSequence)
            && (deferred.notBefore.map { date >= $0 } ?? true) && WiltedAutomationCoordinator.preparationPlan(
                processingPolicy: deferred.processingPolicy, at: date
            ) == .prepareNow
        }.sorted { ($0.requestSequence ?? Int.max) < ($1.requestSequence ?? Int.max) }
        for deferred in eligible {
            guard podcastPreparationTasks[deferred.episodeID] == nil else { continue }
            guard deferred.requestSequence.map({ preparationRequestSequences[deferred.episodeID] == $0 }) ?? true,
                  let episode = episodes.first(where: { $0.id == deferred.episodeID }),
                  !hiddenEpisodeIDs.contains(episode.id), episode.removalKind == nil, episode.retiredAt == nil,
                  episode.downloadState == .completed, !episode.preparationState.isPrepared else {
                removeDeferredAutomaticPreparation(deferred.episodeID)
                continue
            }
            if automaticWorkIsHeld(deferred.episodeID) {
                abandonAutomaticPreparation(for: deferred.episodeID)
                continue
            }
            preparationQueue.leave(deferred.episodeID)
            if prepareEpisode(episode, policySnapshot: deferred.policySnapshot, automatic: true,
                              processingPolicy: deferred.processingPolicy, at: date) {
                removeDeferredAutomaticPreparation(deferred.episodeID, leaveQueue: false, preservePreference: true)
            } else {
                preparationQueue.enter(WiltedMacWaitingPreparation(
                    id: episode.id, title: episode.title, source: episode.feedTitle
                ))
            }
        }
    }

    func removeDeferredAutomaticPreparation(
        _ episodeID: String, leaveQueue: Bool = true, preservePreference: Bool = false
    ) {
        if !preservePreference { clearPreparationPreference(for: episodeID) }
        let oldCount = deferredAutomaticPreparations.count
        deferredAutomaticPreparations.removeAll { $0.episodeID == episodeID }
        guard deferredAutomaticPreparations.count != oldCount else { return }
        if leaveQueue { preparationQueue.leave(episodeID) }
    }

    /// Rebuilds the visible queue only after the library rows exist, then
    /// starts work whose original window is already open. Missing, no-longer-
    /// downloaded, and already-prepared rows cannot be resumed and are pruned.
    func restoreDeferredAutomaticPreparations(at date: Date = Date()) {
        // With a store, only reconciled tickets may restore saved work.
#if canImport(WiltedProducer)
        guard store == nil else { return }
#endif
        let resumable = Set(episodes.compactMap { episode -> String? in
            guard episode.downloadState == .completed, !episode.preparationState.isPrepared else { return nil }
            return episode.id
        })
        deferredAutomaticPreparations.removeAll {
            !resumable.contains($0.episodeID) || hasDeferredPreparationWithdrawal($0.episodeID, sequence: $0.requestSequence)
        }
        Self.persistDeferredAutomaticPreparations(deferredAutomaticPreparations, to: preferences)
        for deferred in deferredAutomaticPreparations {
            guard let episode = episodes.first(where: { $0.id == deferred.episodeID }) else { continue }
            preparationQueue.enter(WiltedMacWaitingPreparation(
                id: episode.id, title: episode.title, source: episode.feedTitle
            ))
            updateEpisode(episode.id) { $0.preparationState = .preparing(stage: Self.preparationQueuedStage) }
        }
        startEligibleAutomaticPreparations(at: date)
    }

    /// Issues this episode's preparation request sequence, or returns the one
    /// it already holds. Called when the reader asks for the episode -- the
    /// Download button or an automation download -- so the place in line is
    /// the click's, not the download completion's.
    @discardableResult
    func registerPreparationRequest(
        for episodeID: String, policySnapshot: Data? = nil, processingPolicy: Data? = nil, at date: Date = Date()
    ) -> Int {
        if let existing = preparationRequestSequences[episodeID] { return existing }
        let sequence = nextPreparationRequestSequence()
        preparationRequestSequences[episodeID] = sequence
        Task { [weak self] in
            await self?.recordWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episodeID,
                requestSequence: sequence, state: .pending, policySnapshot: policySnapshot,
                processingPolicy: processingPolicy, admitting: true, at: date
            )
        }
        return sequence
    }

    /// Takes this episode's place in the preparation line without writing a
    /// ticket; the caller decides whether the request becomes durable.
    func reservePreparationRequest(for episodeID: String) -> Int {
        let sequence = nextPreparationRequestSequence()
        preparationRequestSequences[episodeID] = sequence
        return sequence
    }

    /// Adopts a preparation ticket an admission already wrote, so the model's
    /// counter stays above every durable sequence and a later run for this
    /// episode carries the ticket's own number instead of a lower one.
    func adoptAdmittedPreparation(sequence: Int, for episodeID: String) {
        preparationRequestSequences[episodeID] = sequence
        if sequence > preparationRequestSequence {
            preparationRequestSequence = sequence
            preferences.set(preparationRequestSequence, forKey: Self.preparationRequestSequencePreferenceKey)
        }
    }

    /// Advances and persists the counter without recording a pending request.
    /// A run that is already starting has no place to keep.
    func nextPreparationRequestSequence() -> Int {
        preparationRequestSequence += 1
        preferences.set(preparationRequestSequence, forKey: Self.preparationRequestSequencePreferenceKey)
        return preparationRequestSequence
    }

    /// Takes this subject's request sequence for the run that is starting.
    /// Falls back to a fresh number when the request did not come through a
    /// download (a manual Prepare on an already-downloaded episode).
    ///
    /// Writes nothing. The run records `.pending` itself, awaits admission, and
    /// only then records `.running` (see `reservePreparationAdmission`), so a
    /// run that only queued is never charged an attempt.
    @discardableResult
    func consumePreparationRequest(for episodeID: String) -> Int {
        if let existing = preparationRequestSequences.removeValue(forKey: episodeID) { return existing }
        return nextPreparationRequestSequence()
    }
}
