import Foundation
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

extension WiltedMacModel {
    private static let preparationRecoveryLog = Logger(subsystem: "com.zerodelta.wilted.mac", category: "PreparationRecovery")

    func isWithdrawnDeferredPreparation(_ id: String, sequence: Int) -> Bool {
        let request = preparationPublicationRequests[id]
        return (request?.withdrawn == true && request?.requestSequence == sequence)
            || hasDeferredPreparationWithdrawal(id, sequence: sequence)
    }

    func acknowledgeDeferredPreparationWithdrawal(
        _ id: String, sequence: Int, in store: LocalLibraryStore, atLaunch: Bool = false
    ) async {
        guard (try? ItemID(rawValue: id)) != nil,
              hasDeferredPreparationWithdrawal(id, sequence: sequence) else { return }
        do {
            let current = try await store.workTicket(kind: .podcastPreparation, subjectID: id)
            guard self.store === store, hasDeferredPreparationWithdrawal(id, sequence: sequence) else { return }
            if let current, current.requestSequence < sequence {
                // A queued admission may still be writing this sequence during
                // the live cancellation. Launch has no such writer to await.
                guard atLaunch else { return }
            } else if (current == nil && !atLaunch)
                        || (current?.requestSequence == sequence && current?.state.isTerminal == false) {
                // The store rejects a late write against a newer sequence.
                // If there is no row yet, the cancelled ticket fences late admission.
                let saved = try await store.applyWorkTicketTransition(kind: .podcastPreparation,
                    subjectID: id, requestSequence: sequence, to: .cancelled, at: Timestamp(Date()))
                guard saved.requestSequence > sequence
                    || (saved.requestSequence == sequence && saved.state == .cancelled) else { return }
            }
            guard self.store === store else { return }
            setDeferredPreparationWithdrawal(id, sequence: sequence, pending: false)
        } catch {
            Self.preparationRecoveryLog.warning("Deferred preparation cancellation is still pending.")
        }
    }

    func reconcileWorkTickets(
        in store: LocalLibraryStore, excludingLegacyPreferencesFor invalidatedIDs: Set<String>
    ) async -> WorkTicketReconciliation {
        let encoder = JSONEncoder()
        let withdrawals = Self.deferredPreparationWithdrawals(from: preferences)
        preparationRequestSequence = max(preparationRequestSequence, withdrawals.values.joined().max() ?? 0)
        let storedTickets: [WorkTicket]
        do { storedTickets = try await store.workTickets() } catch {
            // Unreadable tickets may hold Google requests: import nothing over them.
            return WorkTicketReconciliation(
                importedDeferralCount: 0, adoptedDownloadCount: 0, closedRunCount: 0, prunedCount: 0,
                errors: [LocalLibraryStore.WorkTicketReconciliationError(
                    step: .importingDeferrals, subjectID: "work-ticket-recovery", message: LogSafeError.describe(error)
                )])
        }
        let markedSubjects = Set(storedTickets.filter {
            $0.kind == .podcastPreparation && !$0.state.isTerminal && $0.hasCloudPreparationMark
        }.map(\.subjectID))
        let allDeferrals = Self.loadDeferredAutomaticPreparations(from: preferences)
        let savedDeferrals = allDeferrals.filter {
            !invalidatedIDs.contains($0.episodeID) && !markedSubjects.contains($0.episodeID)
                && !hasDeferredPreparationWithdrawal($0.episodeID, sequence: $0.requestSequence)
        }
        // Remove withdrawn or invalidated snapshots before acknowledging
        // withdrawals, so they cannot be imported on a later launch.
        if savedDeferrals != allDeferrals {
            Self.persistDeferredAutomaticPreparations(savedDeferrals, to: preferences)
        }
        var importedDeferrals = savedDeferrals.map { job in
            WorkTicketImportedDeferral(
                subjectID: job.episodeID,
                policySnapshot: try? encoder.encode(job.policySnapshot),
                processingPolicy: job.processingPolicy.isOffPeak
                    ? (job.admittedAt.flatMap {
                        Self.encodeOffPeakProcessingPolicy(job.processingPolicy, admittedAt: $0)
                    } ?? (try? encoder.encode(job.processingPolicy)))
                    : try? encoder.encode(job.processingPolicy),
                requestSequence: job.requestSequence, nextEligibleAt: job.notBefore.map(Timestamp.init)
            )
        }
        // The store-less fallback: a preparation request issued while `store`
        // was nil (or before this launch's bootstrap reached this point) has
        // only ever lived in `preparationRequestSequences`, in memory. Rather
        // than lose it outright, it is carried into the next successful
        // reconcile as an imported deferral, same as a preferences-held
        // off-peak job -- degrading to "picked up a beat late" instead of
        // "silently dropped". `WorkTicketImportedDeferral` only knows one
        // kind (`.podcastPreparation`, matching `reconcileWorkTickets`'s own
        // step 1); an article request carried this way would be misclassified,
        // but a store-less model never reaches `addArticle`'s admission point
        // at all (it returns at the coordinator guard), so no article subject
        // can appear in this dictionary in practice.
        let alreadyImported = invalidatedIDs.union(savedDeferrals.map(\.episodeID)).union(markedSubjects)
        for subjectID in preparationRequestSequences.keys where !alreadyImported.contains(subjectID) {
            let sequence = preparationRequestSequences[subjectID]
            guard !hasDeferredPreparationWithdrawal(subjectID, sequence: sequence) else { continue }
            importedDeferrals.append(WorkTicketImportedDeferral(subjectID: subjectID, requestSequence: sequence))
        }
        // Preferences have no dispatch authority until the store imports them.
        deferredAutomaticPreparations.removeAll()
        do {
            let reconciliationAttempt = startupAttemptCount
            for (id, sequences) in withdrawals {
                for sequence in sequences.sorted() {
                    try Task.checkCancellation()
                    await acknowledgeDeferredPreparationWithdrawal(id, sequence: sequence, in: store, atLaunch: true)
                }
            }
            let reconciliation = try await store.reconcileWorkTickets(
                now: Timestamp(Date()), sequenceFloor: preparationRequestSequence,
                importedDeferrals: importedDeferrals,
                progress: { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.startupAttemptCount == reconciliationAttempt,
                              self.startupState.loadingStep?.acceptsWorkTicketRecoveryProgress == true else { return }
                        self.announceStartupStep(.recoveringWork(
                            action: update.step.startupAction, done: update.done, total: update.total
                        ))
                    }
                }
            )
            if !reconciliation.errors.contains(where: { $0.step == .importingDeferrals }) {
                let remaining = Self.loadDeferredAutomaticPreparations(from: preferences).filter {
                    !savedDeferrals.contains($0)
                        || reconciliation.skippedDeferralSubjectIDs.contains($0.episodeID)
                }
                Self.persistDeferredAutomaticPreparations(remaining, to: preferences)
            }
            preferences.removeObject(forKey: Self.preparationRequestSequencePreferenceKey)

            guard let tickets = try? await store.workTickets() else { return reconciliation }
            preparationRequestSequence = max(preparationRequestSequence, tickets.map(\.requestSequence).max() ?? 0)
            preparationRequestSequences = tickets
                .filter { ($0.kind == .podcastPreparation || $0.kind == .articlePreparation)
                    && ($0.state == .pending || $0.state == .deferred)
                    && !($0.kind == .podcastPreparation && $0.hasCloudPreparationMark)
                    && ($0.kind != .podcastPreparation
                        || !isWithdrawnDeferredPreparation($0.subjectID, sequence: $0.requestSequence)) }
                .reduce(into: [String: Int]()) { result, ticket in result[ticket.subjectID] = ticket.requestSequence }
            return reconciliation
        } catch is CancellationError {
            return WorkTicketReconciliation(
                importedDeferralCount: 0, adoptedDownloadCount: 0, closedRunCount: 0, prunedCount: 0
            )
        } catch {
            return WorkTicketReconciliation(
                importedDeferralCount: 0, adoptedDownloadCount: 0, closedRunCount: 0, prunedCount: 0,
                errors: [LocalLibraryStore.WorkTicketReconciliationError(
                    step: .importingDeferrals, subjectID: "work-ticket-recovery", message: LogSafeError.describe(error)
                )]
            )
        }
    }

    /// Resumes existing durable demand after the library and raw Keep queue load.
    /// A pending download reservation is distinct from an admitted preparation.
    func restorePendingPodcastPreparations(
        in recoveringStore: LocalLibraryStore, at date: Date = Date(), excluding excludedIDs: Set<String> = [],
        resetting resetIDs: Set<String> = []
    ) async {
        guard !isClosingTemporaryState, store === recoveringStore else { return }
        let attempt = startupAttemptCount
        var recoveryFailed = false
        do {
            let savedTickets = try await recoveringStore.workTickets().filter { $0.kind == .podcastPreparation }
            let tickets = savedTickets.filter {
                ($0.state == .pending || $0.state == .deferred) && !$0.hasCloudPreparationMark
            }.sorted {
                if $0.requestSequence != $1.requestSequence { return $0.requestSequence < $1.requestSequence }
                if $0.requestedAt != $1.requestedAt { return $0.requestedAt.date < $1.requestedAt.date }
                return $0.subjectID < $1.subjectID
            }
            let kept = Set(try await recoveringStore.podcastQueueState().episodeIDs.map(\.rawValue))
            let unresolvedPreferences = Self.loadDeferredAutomaticPreparations(from: preferences)
            // Starting a run reserves its place at the gate synchronously. Every
            // start is collected here, in stored sequence order, and performed
            // together after the loop: the awaits above and below may not let
            // one recovered ticket reserve ahead of an earlier one.
            var starts: [() -> Void] = []
            for ticket in tickets {
                guard !isClosingTemporaryState, store === recoveringStore, startupAttemptCount == attempt else { return }
                guard !excludedIDs.contains(ticket.subjectID), canProjectRecoveredPreparation(ticket),
                      podcastPreparationTasks[ticket.subjectID] == nil,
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
                // A speech-parked ticket is never dispatched here: it shows its waiting row (Cancel
                // stays available) and arms the probe, which alone resumes it. Off-peak members fall
                // through to the saved-window branch and wait for an opening.
                if ticket.isSpeechServiceWaiting, let snapshot, processing?.isOffPeak != true {
                    starts.append {
                        guard self.canProjectRecoveredPreparation(ticket) else { return }
                        self.parkAdmittedPreparation(episode, ticket: ticket, processing: processing ?? .immediate,
                                                     snapshot: snapshot)
                    }
                    continue
                }
                // A ticket deferred by its own run (`deferRunningWorkTicket`)
                // waits here for its time like any admission deadline.
                let waitingForDeadline = ticket.nextEligibleAt.map { $0.date > date } ?? false
                let isKept = kept.contains(episode.id) && podcastQueueIDs.contains(episode.id)
                // A saved off-peak admission can come from a completed download
                // outside Keep, just like an original preference-only admission.
                guard isKept || (snapshot != nil && processing?.isOffPeak == true) else { continue }
                if let snapshot {
                    if let processing, processing.isOffPeak {
                        starts.append {
                            guard self.canProjectRecoveredPreparation(ticket) else { return }
                            self.adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
                            self.parkAdmittedPreparation(
                                episode, ticket: ticket, processing: processing, snapshot: snapshot
                            )
                        }
                        continue
                    }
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
                            guard self.canProjectRecoveredPreparation(ticket) else { return }
                            self.adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
                            self.removeDeferredAutomaticPreparation(episode.id)
                            self.prepareEpisode(episode, policySnapshot: snapshot, automatic: true,
                                                processingPolicy: processing, at: date)
                        }
                    case .deferUntilOffPeak:
                        starts.append {
                            guard self.canProjectRecoveredPreparation(ticket) else { return }
                            self.parkAdmittedPreparation(episode, ticket: ticket, processing: admittedProcessing, snapshot: snapshot)
                        }
                    }
                } else {
                    // If importing its matching preference failed, borrowing
                    // today's settings would silently change this reservation.
                    guard !unresolvedPreferences.contains(where: {
                        $0.episodeID == ticket.subjectID && $0.requestSequence == ticket.requestSequence
                    }) else { continue }
                    // Unadmitted reservations cannot acquire today's policy
                    // before their durable eligibility deadline.
                    guard !waitingForDeadline, !resetIDs.contains(episode.id) else { continue }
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
                        guard self.canProjectRecoveredPreparation(ticket) else { return }
                        self.adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
                        if self.automationSettings.prepareEverythingDownloaded { self.prepareEpisode(episode, automatic: true) }
                        else { self.admitAutomaticPreparation(for: episode, at: date) }
                    }
                }
            }
            guard !isClosingTemporaryState, store === recoveringStore, startupAttemptCount == attempt else { return }
            for start in starts { start() }
            if !resetIDs.isEmpty {
                let ticketsByID = Dictionary(uniqueKeysWithValues: savedTickets.map { ($0.subjectID, $0) })
                for id in resetIDs.subtracting(excludedIDs).sorted() {
                    try await restoreResetPreparation(id, in: recoveringStore, ticket: ticketsByID[id], at: date)
                }
            }
        } catch {
            recoveryFailed = true
            Self.preparationRecoveryLog.warning("Pending preparation recovery stopped: \(String(describing: error), privacy: .public)")
        }
        if recoveryFailed, podcastOperationMessage == nil, !isClosingTemporaryState,
           store === recoveringStore, startupAttemptCount == attempt {
            podcastOperationMessage = "Some saved preparations could not be restored. Prepare them again from Larder."
        }
    }

    /// A reset marker can outlive admission. An admitted ticket owns its
    /// policy and waits, and a request settled since the marker stays settled.
    private func restoreResetPreparation(
        _ id: String, in recoveringStore: LocalLibraryStore, ticket: WorkTicket?, at date: Date
    ) async throws {
        if let ticket {
            if ticket.hasCloudPreparationMark { return }
            if ticket.state.isTerminal {
                let marker = try await recoveringStore.preparationJournal(
                    for: LocalLibraryStore.resetPreparationRequestPrefix + id
                ).last
                if let marker, ticket.updatedAt >= marker.status.emittedAt { return }
            } else if ticket.policySnapshot != nil || ticket.processingPolicy != nil
                        || ticket.nextEligibleAt.map({ $0.date > date }) == true || ticket.state != .pending {
                return
            }
        }
        guard !isClosingTemporaryState, store === recoveringStore, canDispatchScheduledPreparation(id),
              ticket.map({ !isWithdrawnDeferredPreparation(id, sequence: $0.requestSequence) }) ?? true,
              podcastPreparationTasks[id] == nil,
              let episode = episodes.first(where: { $0.id == id }), !episode.isAudiobook else { return }
        admitAutomaticPreparation(for: episode, at: date)
        await saveRecoveryDeferral(for: id)
    }

    /// Make the renewed off-peak policy durable while its reset marker is still
    /// present. The next launch can recover this ticket directly.
    func saveRecoveryDeferral(for id: String) async {
        guard let job = deferredAutomaticPreparations.first(where: { $0.episodeID == id }),
              let sequence = job.requestSequence,
              let snapshot = try? JSONEncoder().encode(job.policySnapshot) else { return }
        let processing: Data?
        if job.processingPolicy.isOffPeak, let admittedAt = job.admittedAt {
            processing = Self.encodeOffPeakProcessingPolicy(job.processingPolicy, admittedAt: admittedAt)
        } else {
            processing = try? JSONEncoder().encode(job.processingPolicy)
        }
        guard let processing else { return }
        if await recordQueuedPreparation(kind: .podcastPreparation, subjectID: id, sequence: sequence,
                                         policySnapshot: snapshot, processingPolicy: processing) {
            clearPreparationPreference(for: id, through: sequence)
        }
    }

    func parkAdmittedPreparation(
        _ episode: WiltedMacEpisode, ticket: WorkTicket,
        processing: WiltedAutomationProcessingPolicy, snapshot: PodcastPreparationPolicySnapshot
    ) {
        guard !isWithdrawnDeferredPreparation(episode.id, sequence: ticket.requestSequence) else { return }
        adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
        clearCloudPrepareRowState(for: episode.id)
        deferredAutomaticPreparations.removeAll { $0.episodeID == episode.id }
        let existingAdmission = Self.loadDeferredAutomaticPreparations(from: preferences).first {
            $0.episodeID == episode.id && $0.requestSequence == ticket.requestSequence
        }?.admittedAt
        deferredAutomaticPreparations.append(DeferredAutomaticPreparation(
            episodeID: episode.id, processingPolicy: processing, policySnapshot: snapshot,
            admittedAt: Self.offPeakAdmissionTime(from: ticket.processingPolicy) ?? existingAdmission,
            notBefore: ticket.nextEligibleAt?.date, requestSequence: ticket.requestSequence,
            startupRetry: ticket.failureKind == WorkTicketStartupInterruption.interrupted.rawValue,
            speechWait: ticket.isSpeechServiceWaiting))
        preparationQueue.enter(WiltedMacWaitingPreparation(id: episode.id, title: episode.title, source: episode.feedTitle))
        let stage: String
        if ticket.failureKind == WorkTicketStartupInterruption.interrupted.rawValue {
            stage = Self.startupRetryStage
        } else if ticket.isSpeechServiceWaiting {
            stage = Self.speechServiceWaitingStage
        } else if let wait = LabellingWait(ticket) {
            stage = WiltedMacLabellerWait.rowLabel(wait)
        } else {
            stage = Self.preparationQueuedStage
        }
        updateEpisode(episode.id) { $0.preparationState = .preparing(stage: stage) }
        if ticket.isSpeechServiceWaiting {
            // Only the probe resumes this ticket, never a deadline; off-peak members wait for an opening.
            if !processing.isOffPeak { armSpeechServiceProbe() }
        } else if !processing.isOffPeak, let deadline = ticket.nextEligibleAt?.date {
            scheduleNonOffPeakPreparationRetry(
                subjectID: episode.id, requestSequence: ticket.requestSequence, notBefore: deadline
            )
        }
        // Same call as after `labellerWaiting`: republish the acknowledged generation's
        // waiting status so a queued/active line does not linger on the iPhone.
        librarySyncController?.requestPublish()
    }

    /// Arms one exact deferred non-Off-peak request. No other ticket is read or resumed.
    func scheduleNonOffPeakPreparationRetry(
        subjectID: String, requestSequence: Int, notBefore: Date
    ) {
        guard !isClosingTemporaryState, let store,
              !hasActiveCloudPreparation(subjectID) else { return }
        preparationRetryTimers[subjectID]?.cancel()
        preparationRetryTimers[subjectID] = Task { [weak self, weak store] in
            let delay = max(0, notBefore.timeIntervalSinceNow)
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.preparationRetryTimers[subjectID] = nil
            guard let store, self.store === store else { return }
            await self.resumeNonOffPeakPreparation(
                subjectID: subjectID, requestSequence: requestSequence, notBefore: notBefore
            )
        }
    }

    /// Reads one admitted ticket after its run records a provider wait.
    func scheduleNonOffPeakPreparationRetry(subjectID: String, requestSequence: Int) async {
        guard !isClosingTemporaryState, let store,
              let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: subjectID),
              ticket.requestSequence == requestSequence, ticket.state == .deferred,
              !ticket.hasCloudPreparationMark,
              !ticket.isSpeechServiceWaiting, let deadline = ticket.nextEligibleAt?.date else { return }
        if let data = ticket.processingPolicy,
           let policy = try? JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: data),
           policy.isOffPeak { return }
        scheduleNonOffPeakPreparationRetry(
            subjectID: subjectID, requestSequence: requestSequence, notBefore: deadline
        )
    }

    /// Revalidates one retry's ticket, policy, owner, input and feed before dispatch.
    private func resumeNonOffPeakPreparation(
        subjectID: String, requestSequence: Int, notBefore: Date
    ) async {
        guard !isClosingTemporaryState, let store,
              !isWithdrawnDeferredPreparation(subjectID, sequence: requestSequence),
              preparationRequestSequences[subjectID].map({ $0 <= requestSequence }) ?? true,
              canDispatchScheduledPreparation(subjectID), !hiddenEpisodeIDs.contains(subjectID),
              podcastPreparationTasks[subjectID] == nil,
              let episode = episodes.first(where: { $0.id == subjectID }),
              !episode.isAudiobook, !episode.preparationState.isPrepared,
              let itemID = try? ItemID(rawValue: subjectID) else { return }
        let now = Date()
        guard now >= notBefore,
              let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: subjectID),
              ticket.requestSequence == requestSequence, ticket.state == .deferred,
              !ticket.hasCloudPreparationMark,
              !ticket.isSpeechServiceWaiting,
              let recordedDeadline = ticket.nextEligibleAt?.date,
              abs(recordedDeadline.timeIntervalSince(notBefore)) < 0.001,
              recordedDeadline <= now,
              canProjectRecoveredPreparation(ticket),
              let policySnapshotData = ticket.policySnapshot,
              let snapshot = try? JSONDecoder().decode(
                PodcastPreparationPolicySnapshot.self, from: policySnapshotData
              ) else { return }

        let processing: WiltedAutomationProcessingPolicy
        if let data = ticket.processingPolicy {
            guard let decoded = try? JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: data),
                  !decoded.isOffPeak,
                  WiltedAutomationCoordinator.preparationPlan(processingPolicy: decoded, at: now) == .prepareNow else {
                return
            }
            processing = decoded
        } else {
            processing = .immediate
        }
        var orderedQueueIDs: [String] = []
        do {
            guard let record = try await store.podcastEpisode(for: itemID) else { return }
            let feedID = record.feedID
            guard let subscription = try await store.subscription(for: feedID), subscription.enabled,
                  try await store.removalKind(for: itemID) == nil,
                  try await store.cloudPreparationImportState(for: itemID) == .none,
                  try await store.requiresForcedRedownload(for: itemID) == false,
                  let download = try await store.download(for: itemID), download.status == .completed,
                  let audioURL = download.localURL,
                  FileManager.default.fileExists(atPath: audioURL.path) else { return }
            let queue = try await store.podcastQueueState()
            guard queue.episodeIDs.contains(itemID),
                  let held = await refreshPossibleDuplicateHolds(from: store), !held.contains(subjectID),
                  !EpisodeAdmissionService.suppressesAutomaticPreparation(
                    try await store.feedAutomationPolicy(for: feedID)
                  ), let contentHash = download.contentHash, !contentHash.isEmpty else { return }
            orderedQueueIDs = queue.episodeIDs.map(\.rawValue)
            try await store.requirePodcastEpisodeLocalAdmission(episodeID: itemID)
            guard try await backgroundInputIsUnprepared(
                itemID, contentHash: contentHash, ticket: ticket, in: store
            ) else { return }
        } catch {
            return
        }
        guard !isClosingTemporaryState, self.store === store,
              !isWithdrawnDeferredPreparation(subjectID, sequence: requestSequence),
              canDispatchScheduledPreparation(subjectID), !hiddenEpisodeIDs.contains(subjectID),
              podcastPreparationTasks[subjectID] == nil,
              let current = try? await store.workTicket(kind: .podcastPreparation, subjectID: subjectID),
              current.requestSequence == requestSequence, current.state == .deferred,
              current.attemptCount == ticket.attemptCount,
              let currentDeadline = current.nextEligibleAt?.date,
              abs(currentDeadline.timeIntervalSince(notBefore)) < 0.001,
              current.processingPolicy == ticket.processingPolicy,
              current.policySnapshot == ticket.policySnapshot else { return }

        podcastQueueIDs = orderedQueueIDs
        adoptAdmittedPreparation(sequence: requestSequence, for: subjectID)
        if prepareEpisode(
            episode, policySnapshot: snapshot, automatic: true,
            processingPolicy: processing, at: now
        ) {
            removeDeferredAutomaticPreparation(subjectID, leaveQueue: false, preservePreference: true)
        }
    }

    func canProjectRecoveredPreparation(_ ticket: WorkTicket) -> Bool {
        let request = preparationPublicationRequests[ticket.subjectID]
        return !isWithdrawnDeferredPreparation(ticket.subjectID, sequence: ticket.requestSequence)
            && !(request?.withdrawn == true && request?.requestSequence == nil)
            && (request?.requestSequence ?? ticket.requestSequence) <= ticket.requestSequence
            && (preparationRequestSequences[ticket.subjectID] ?? ticket.requestSequence) <= ticket.requestSequence
    }

    func canDispatchScheduledPreparation(_ episodeID: String) -> Bool {
        !isClosingTemporaryState && !hiddenEpisodeIDs.contains(episodeID)
            && preparationPublicationRequests[episodeID]?.withdrawn != true
            && episodes.contains {
                $0.id == episodeID && $0.removalKind == nil && $0.retiredAt == nil
                    && $0.downloadState == .completed && !$0.preparationState.isPrepared
            }
    }

    /// Supplies startup parking only for an acknowledged scheduled admission.
    func startupInterruptionDeferral(
        for episode: WiltedMacEpisode, scheduled: Bool, attempt: PreparationAttemptIdentity, ticket: WorkTicket?
    ) -> (@Sendable (Date) async -> Bool)? {
        guard scheduled, let store,
              let processing = ticket?.processingPolicy.flatMap({
                  try? JSONDecoder().decode(WiltedAutomationProcessingPolicy.self, from: $0)
              }), processing.isOffPeak,
              let snapshot = ticket?.policySnapshot.flatMap({
                  try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: $0)
              }) else { return nil }
        return { [weak self] date in
            guard let self else { return false }
            return await self.parkStartupInterruption(
                episode, attempt: attempt, store: store, processing: processing, snapshot: snapshot, at: date)
        }
    }

    private func parkStartupInterruption(
        _ episode: WiltedMacEpisode, attempt: PreparationAttemptIdentity, store: LocalLibraryStore,
        processing: WiltedAutomationProcessingPolicy, snapshot: PodcastPreparationPolicySnapshot, at date: Date
    ) async -> Bool {
        let id = episode.id
        guard !Task.isCancelled, self.store === store, isCurrentPreparationAttempt(attempt, for: id),
              canDispatchScheduledPreparation(id), !automaticWorkIsHeld(id) else { return false }
        let parked: WorkTicket
        do {
            guard let ticket = try await store.deferRunningWorkTicketForStartupInterruption(
                subjectID: id, requestSequence: attempt.requestSequence, attemptCount: attempt.attemptCount,
                at: Timestamp(date)
            ) else { return false }
            parked = ticket
        } catch {
            Self.preparationRecoveryLog.warning("Could not save startup retry: \(LogSafeError.describe(error), privacy: .public)")
            return false
        }
        if isCurrentPreparationAttempt(attempt, for: id), self.store === store {
            if Task.isCancelled || !canDispatchScheduledPreparation(id) || automaticWorkGate(id) == .held {
                await recordWorkTicketTransition(kind: .podcastPreparation, subjectID: id,
                    requestSequence: attempt.requestSequence, state: .cancelled)
                if isCurrentPreparationAttempt(attempt, for: id) { markPreparationCancelled(id, again: false) }
            } else {
                parkAdmittedPreparation(episode, ticket: parked, processing: processing, snapshot: snapshot)
                podcastOperationMessage = "\(episode.title) could not start. Wilted queued it to retry."
            }
        }
        return true
    }
}
#endif
