import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

struct WiltedBackgroundPreparationCandidate {
    let ticket: WorkTicket
    let episode: WiltedMacEpisode
    let policy: PodcastPreparationPolicySnapshot
    let processing: WiltedAutomationProcessingPolicy
}

private enum WiltedBackgroundWorkerResult {
    case finished(Result<PodcastPreparationResult, Error>)
    case stopped
}

extension WiltedMacModel {
    /// Executes only durable, already admitted podcast preparations. This
    /// path projects candidate rows from the open store without running the
    /// foreground bootstrap, library reload, playback, or automatic intake.
    func runBackgroundPreparations(
        session: WiltedBackgroundSession, now: @escaping @MainActor () -> Date
    ) async throws {
        guard !session.shouldYield, let store else { return }
        let admissions = try await savedBackgroundPreparationCandidates(in: store, session: session, now: now())
        guard !admissions.isEmpty, !session.shouldYield else { return }
        configurePreparationPipeline(store, background: true)
        guard let pipeline = podcastPreparationPipeline else { return }

        // Project each due episode once. The store and time are checked again
        // at dispatch, after any wait behind earlier episodes.
        episodes = admissions.map(\.episode)
        for candidate in admissions {
            guard !session.shouldYield else { return }
            try await runBackgroundPreparation(
                candidate, pipeline: pipeline, store: store, session: session, now: now
            )
        }
    }

    private func runBackgroundPreparation(
        _ candidate: WiltedBackgroundPreparationCandidate,
        pipeline: PodcastPreparationPipeline,
        store: LocalLibraryStore,
        session: WiltedBackgroundSession,
        now: @escaping @MainActor () -> Date
    ) async throws {
        let episode = candidate.episode
        let ticket = candidate.ticket
        let sequence = ticket.requestSequence
        let expectedAttempt = ticket.attemptCount + 1
        let event = WiltedBackgroundHistory.Event(
            kind: .episode, title: episode.title, startedAt: now(), outcome: .running, afterQuit: true
        )
        guard !session.shouldYield,
              !hasDeferredPreparationWithdrawal(episode.id, sequence: sequence),
              !automaticWorkIsHeld(episode.id),
              await backgroundCandidateIsCurrent(candidate, store: store, at: now()),
              WiltedAutomationCoordinator.preparationPlan(
                  processingPolicy: candidate.processing, at: now()
              ) == .prepareNow else { return }
        try session.begin(event, episodeID: episode.id, sequence: sequence, attempt: expectedAttempt)
        let claimed: WorkTicket?
        do {
            claimed = try await store.beginBackgroundPodcastPreparation(
                subjectID: episode.id, requestSequence: sequence,
                expectedAttemptCount: expectedAttempt, at: Timestamp(now())
            )
        } catch {
            try session.finish(terminal(event, .failed, reason: .changedOwner, at: now()))
            throw error
        }
        guard let claimed, claimed.requestSequence == sequence, claimed.attemptCount == expectedAttempt,
              claimed.state == .running else {
            try session.finish(terminal(event, .skipped, reason: .withdrawn, at: now()))
            return
        }

        let attempt = try PreparationAttemptIdentity(requestSequence: sequence, attemptCount: expectedAttempt)
        let run = WiltedBackgroundRun(
            event: event, episodeID: episode.id, sequence: sequence, attempt: expectedAttempt
        )
        if session.stopRequested(for: event.id) {
            let outcome = try await Self.recoverBackgroundEpisode(run, stopped: true, in: store)
            let reason: WiltedBackgroundHistory.Reason = session.isEnabled() ? .stoppedByUser : .disabled
            try session.finish(terminal(event, outcome, reason: reason, at: now()))
            return
        }

        session.progress("Preparing", for: event.id)
        do {
            let itemID = try ItemID(rawValue: episode.id)
            let guardForRun = BackgroundPreparationGuard(
                episodeID: itemID, attempt: attempt, stopRequested: session.cancellationCheck(for: event.id)
            )
            let result = try await BackgroundPreparationGuard.$current.withValue(guardForRun) {
                try await runBackgroundPipeline(
                    pipeline, episodeID: itemID, policy: candidate.policy,
                    attempt: attempt, session: session, eventID: event.id, store: store
                )
            }
            let outcome = try await Self.recoverBackgroundEpisode(run, stopped: false, in: store)
            let eventOutcome: WiltedBackgroundHistory.Outcome = outcome == .completed ? .completed : .interrupted
            let reason: WiltedBackgroundHistory.Reason? = if outcome != .completed {
                .interrupted
            } else if result.adRemovalOutcome == "uncertain" || result.warning != nil {
                .originalKept
            } else {
                nil
            }
            try session.finish(terminal(event, eventOutcome, reason: reason, at: now()))
        } catch {
            let stopped = session.stopRequested(for: event.id)
            let outcome = try await Self.recoverBackgroundEpisode(run, stopped: stopped, in: store)
            let result: WiltedBackgroundHistory.Outcome
            let reason: WiltedBackgroundHistory.Reason?
            if outcome == .completed {
                result = .completed
                reason = nil
            } else if outcome == .stopped {
                result = .stopped
                reason = session.isEnabled() ? .stoppedByUser : .disabled
            } else if (error as? PodcastPreparationError)?.isLabellerWaiting == true
                        || (error as? PodcastPreparationError) == .workerStartupWaiting {
                result = .waiting
                reason = .waitingForRetry
            } else {
                result = .failed
                reason = (error as? PodcastPreparationError) == .workerStartupInterrupted
                    ? .interrupted : .processingFailed
            }
            try session.finish(terminal(event, result, reason: reason, at: now()))
        }
    }

    private func backgroundCandidateIsCurrent(
        _ candidate: WiltedBackgroundPreparationCandidate,
        store: LocalLibraryStore,
        at now: Date
    ) async -> Bool {
        guard let itemID = try? ItemID(rawValue: candidate.ticket.subjectID),
              !hasDeferredPreparationWithdrawal(candidate.ticket.subjectID, sequence: candidate.ticket.requestSequence) else {
            return false
        }
        do {
            guard let current = try await store.workTicket(
                kind: .podcastPreparation, subjectID: candidate.ticket.subjectID
            ), current.requestSequence == candidate.ticket.requestSequence,
               current.attemptCount == candidate.ticket.attemptCount,
               current.state == .pending || current.state == .deferred,
               current.nextEligibleAt.map({ $0.date <= now }) ?? true,
               current.policySnapshot == candidate.ticket.policySnapshot,
               current.processingPolicy == candidate.ticket.processingPolicy,
               WiltedAutomationCoordinator.preparationPlan(processingPolicy: candidate.processing, at: now) == .prepareNow else {
                return false
            }
            guard let episode = try await store.podcastEpisode(for: itemID),
                  try await store.removalKind(for: itemID) == nil,
                  let subscription = try await store.subscription(for: episode.feedID), subscription.enabled,
                  try await store.cloudPreparationImportState(for: itemID) == .none,
                  try await store.requiresForcedRedownload(for: itemID) == false,
                  let download = try await store.download(for: itemID), download.status == .completed,
                  let audioURL = download.localURL,
                  FileManager.default.fileExists(atPath: audioURL.path),
                  let contentHash = download.contentHash, !contentHash.isEmpty else { return false }
            let heldIDs = try await store.podcastEpisodeIdentityReviewHeldIDs()
            guard !heldIDs.contains(itemID) else { return false }
            guard try await backgroundInputIsUnprepared(
                itemID, contentHash: contentHash, ticket: current, in: store
            ) else { return false }
            try await store.requirePodcastEpisodeLocalAdmission(episodeID: itemID)
            return true
        } catch {
            return false
        }
    }

    /// A completed download already has a ready revision. Only a distinct
    /// output, a current outcome or a successful journal proves preparation.
    func backgroundInputIsUnprepared(
        _ itemID: ItemID, contentHash: String, ticket: WorkTicket, in store: LocalLibraryStore
    ) async throws -> Bool {
        guard let ready = try await store.readyRevision(for: itemID) else { return true }
        let source = try await store.resolvePodcastRevision(itemID: itemID, contentHash: contentHash)
        guard ready.revisionID == source else { return false }
        if let outcome = try await store.preparationOutcome(for: itemID, revisionID: source),
           outcome.eligibility == .current { return false }
        guard ticket.attemptCount == 0 else { return true }
        let journal = try await store.preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: itemID)
        )
        return !journal.contains { entry in
            guard entry.status.terminal, let result = entry.status.terminalResult else { return false }
            return result.outcome == .succeeded && result.revisionID == source
        }
    }

    private func runBackgroundPipeline(
        _ pipeline: PodcastPreparationPipeline,
        episodeID: ItemID,
        policy: PodcastPreparationPolicySnapshot,
        attempt: PreparationAttemptIdentity,
        session: WiltedBackgroundSession,
        eventID: UUID,
        store: LocalLibraryStore
    ) async throws -> PodcastPreparationResult {
        let result: Result<PodcastPreparationResult, Error> = await withTaskGroup(
            of: WiltedBackgroundWorkerResult.self
        ) { group in
            group.addTask {
                do {
                    let value = try await pipeline.prepare(
                        episodeID: episodeID, policy: policy, attempt: attempt,
                        onStatus: { progress in
                            let key = Self.backgroundProgressKey(progress.stage)
                            Task { @MainActor in session.progress(key, for: eventID) }
                        },
                        deferStartupInterruption: { date in
                            do {
                                return try await store.deferRunningWorkTicketForStartupInterruption(
                                    subjectID: episodeID.rawValue,
                                    requestSequence: attempt.requestSequence,
                                    attemptCount: attempt.attemptCount, at: Timestamp(date)
                                ) != nil
                            } catch { return false }
                        }
                    )
                    return .finished(.success(value))
                } catch {
                    return .finished(.failure(error))
                }
            }
            group.addTask {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) }
                    catch { return .stopped }
                    if await MainActor.run(body: { session.stopRequested(for: eventID) }) {
                        return .stopped
                    }
                }
                return .stopped
            }
            guard let first = await group.next() else { return .failure(CancellationError()) }
            switch first {
            case .finished(let value):
                group.cancelAll()
                return value
            case .stopped:
                group.cancelAll()
                while let next = await group.next() {
                    if case .finished(let value) = next { return value }
                }
                return .failure(CancellationError())
            }
        }
        return try result.get()
    }

    func recordBackgroundSkip(
        _ session: WiltedBackgroundSession, title: String?, reason: WiltedBackgroundHistory.Reason, at date: Date
    ) {
        let event = WiltedBackgroundHistory.Event(
            kind: .episode, title: title, startedAt: date, finishedAt: date,
            outcome: .skipped, reason: reason, afterQuit: true
        )
        try? session.history.record(event)
    }

    nonisolated static func backgroundProgressKey(_ stage: String) -> String {
        let components = stage.lowercased().split(separator: ".")
        switch components.first {
        case "download": return "Downloading"
        case "transcript", "speech": return "Transcribing"
        case "ads": return components.dropFirst().first == "cut" ? "Rendering" : "Finding ads"
        case "audio": return components.dropFirst().first == "publish" ? "Verifying" : "Rendering"
        case "render", "cut": return "Rendering"
        case "verify", "commit", "publish": return "Verifying"
        default: return "Preparing"
        }
    }

    private func terminal(
        _ event: WiltedBackgroundHistory.Event,
        _ outcome: WiltedBackgroundHistory.Outcome,
        reason: WiltedBackgroundHistory.Reason?, at date: Date
    ) -> WiltedBackgroundHistory.Event {
        WiltedBackgroundHistory.Event(
            id: event.id, kind: event.kind, title: event.title,
            startedAt: event.startedAt, finishedAt: date,
            outcome: outcome, reason: reason, afterQuit: event.afterQuit
        )
    }
}
#endif
