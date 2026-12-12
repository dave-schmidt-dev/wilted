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
        let allDeferrals = Self.loadDeferredAutomaticPreparations(from: preferences)
        let savedDeferrals = allDeferrals.filter {
            !invalidatedIDs.contains($0.episodeID)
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
                processingPolicy: try? encoder.encode(job.processingPolicy),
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
        let alreadyImported = invalidatedIDs.union(savedDeferrals.map(\.episodeID))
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
                }
                Self.persistDeferredAutomaticPreparations(remaining, to: preferences)
            }
            preferences.removeObject(forKey: Self.preparationRequestSequencePreferenceKey)

            guard let tickets = try? await store.workTickets() else { return reconciliation }
            preparationRequestSequence = max(preparationRequestSequence, tickets.map(\.requestSequence).max() ?? 0)
            preparationRequestSequences = tickets
                .filter { ($0.kind == .podcastPreparation || $0.kind == .articlePreparation)
                    && ($0.state == .pending || $0.state == .deferred)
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
                $0.state == .pending || $0.state == .deferred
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
                // A ticket deferred by its own run (`deferRunningWorkTicket`)
                // waits here for its time like any admission deadline.
                let waitingForDeadline = ticket.nextEligibleAt.map { $0.date > date } ?? false
                let isKept = kept.contains(episode.id) && podcastQueueIDs.contains(episode.id)
                // A saved off-peak admission can come from a completed download
                // outside Keep, just like an original preference-only admission.
                guard isKept || (snapshot != nil && processing?.isOffPeak == true) else { continue }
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
              let snapshot = try? JSONEncoder().encode(job.policySnapshot),
              let processing = try? JSONEncoder().encode(job.processingPolicy) else { return }
        if await recordQueuedPreparation(kind: .podcastPreparation, subjectID: id, sequence: sequence,
                                         policySnapshot: snapshot, processingPolicy: processing) {
            clearPreparationPreference(for: id, through: sequence)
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
            guard ticket.nextEligibleAt != nil,
                  !deferredAutomaticPreparations.contains(where: { $0.episodeID == id }),
                  let itemID = try? ItemID(rawValue: id) else { continue }
            // A later member of a serial recovery batch can still project
            // completed audio while its forced replacement is pending.
            guard (try? await parkingStore.requiresForcedRedownload(for: itemID)) == false,
                  !isClosingTemporaryState, store === parkingStore,
                  podcastPreparationTasks[id] == nil,
                  canProjectRecoveredPreparation(ticket),
                  !deferredAutomaticPreparations.contains(where: { $0.episodeID == id }),
                  preparationRequestSequences[id].map({ $0 == ticket.requestSequence }) ?? true,
                  podcastQueueIDs.contains(id), !hiddenEpisodeIDs.contains(id),
                  let episode = episodes.first(where: { $0.id == id }),
                  !episode.isAudiobook, episode.removalKind == nil, episode.retiredAt == nil,
                  episode.downloadState == .completed, !episode.preparationState.isPrepared else { continue }
            guard !automaticWorkIsHeld(id) else { continue }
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
    func parkAdmittedPreparation(
        _ episode: WiltedMacEpisode, ticket: WorkTicket,
        processing: WiltedAutomationProcessingPolicy, snapshot: PodcastPreparationPolicySnapshot
    ) {
        guard !isWithdrawnDeferredPreparation(episode.id, sequence: ticket.requestSequence) else { return }
        adoptAdmittedPreparation(sequence: ticket.requestSequence, for: episode.id)
        deferredAutomaticPreparations.removeAll { $0.episodeID == episode.id }
        deferredAutomaticPreparations.append(DeferredAutomaticPreparation(
            episodeID: episode.id, processingPolicy: processing, policySnapshot: snapshot,
            notBefore: ticket.nextEligibleAt?.date, requestSequence: ticket.requestSequence,
            startupRetry: ticket.failureKind == WorkTicketStartupInterruption.interrupted.rawValue))
        preparationQueue.enter(WiltedMacWaitingPreparation(id: episode.id, title: episode.title, source: episode.feedTitle))
        let stage: String
        if ticket.failureKind == WorkTicketStartupInterruption.interrupted.rawValue {
            stage = Self.startupRetryStage
        } else if let wait = LabellingWait(ticket) {
            stage = WiltedMacLabellerWait.rowLabel(wait)
        } else {
            stage = Self.preparationQueuedStage
        }
        updateEpisode(episode.id) { $0.preparationState = .preparing(stage: stage) }
        // Same call as after `labellerWaiting`: republish the acknowledged generation's
        // waiting status so a queued/active line does not linger on the iPhone.
        librarySyncController?.requestPublish()
    }

    private func canProjectRecoveredPreparation(_ ticket: WorkTicket) -> Bool {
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
