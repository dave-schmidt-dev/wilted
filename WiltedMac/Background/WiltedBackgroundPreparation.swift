import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

struct WiltedBackgroundPreparationCandidate {
    let ticket: WorkTicket
    let episode: WiltedMacEpisode
    let policy: PodcastPreparationPolicySnapshot
    let policyData: Data
    let processing: WiltedAutomationProcessingPolicy
    let processingPolicyData: Data
    let admittedAt: Date
    let member: WiltedOffPeakBatch.Member
    let opening: Date
}

private enum WiltedBackgroundWorkerResult {
    case finished(Result<PodcastPreparationResult, Error>)
    case stopped
}

extension WiltedMacModel {
    func runBackgroundPreparation(
        _ candidate: WiltedBackgroundPreparationCandidate,
        pipeline: PodcastPreparationPipeline,
        store: LocalLibraryStore,
        session: WiltedBackgroundSession,
        now: @escaping @MainActor () -> Date
    ) async throws {
        let episode = candidate.episode
        let ticket = candidate.ticket
        let sequence = ticket.requestSequence
        let expectedAttempt = candidate.member.attemptCount + 1
        let event = WiltedBackgroundHistory.Event(
            kind: .episode, title: episode.title, startedAt: now(), outcome: .running, afterQuit: true
        )
        // Each way a candidate does not run keeps its own typed reason, so the
        // Recent windows list can say what actually happened.
        guard !session.shouldYield else {
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: nil, finishedAt: now(),
                outcome: .skipped, reason: "yielded"
            )
            return
        }
        guard !hasDeferredPreparationWithdrawal(episode.id, sequence: sequence) else {
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: nil, finishedAt: now(),
                outcome: .skipped, reason: "withdrawn"
            )
            return
        }
        guard !automaticWorkIsHeld(episode.id) else {
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: nil, finishedAt: now(),
                outcome: .skipped, reason: "held"
            )
            return
        }
        guard await backgroundCandidateIsCurrent(candidate, store: store, at: now()) else {
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: nil, finishedAt: now(),
                outcome: .skipped, reason: "not-current"
            )
            return
        }
        // A Cloud run holds the cross-process job lock from before its ticket is
        // claimed until its spend is concluded. When the app or another helper
        // keeps it past the wait limit, the ticket stays as it is and a later
        // pass tries again.
        var cloudJobLock: WiltedCloudJobLock?
        defer { cloudJobLock?.release() }
        switch await takeCloudJobLock(settings: Self.loadAutomationSettings(from: preferences)) {
        case .notNeeded:
            break
        case let .held(lock):
            cloudJobLock = lock
        case .busy, .cancelled:
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: nil, finishedAt: now(),
                outcome: .skipped, reason: "cloud-busy"
            )
            return
        }
        try session.begin(event, episodeID: episode.id, sequence: sequence, attempt: expectedAttempt)
        let claimed: WorkTicket?
        do {
            claimed = try await store.beginOffPeakPodcastPreparation(
                subjectID: episode.id, requestSequence: sequence,
                expectedAttemptCount: expectedAttempt, opening: candidate.opening,
                contentHash: candidate.member.contentHash,
                policySnapshot: candidate.policyData,
                processingPolicy: candidate.processingPolicyData,
                admittedAt: candidate.admittedAt, foreground: false, at: Timestamp(now())
            )
        } catch {
            try session.finish(terminal(event, .failed, reason: .changedOwner, at: now()))
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: event.startedAt, finishedAt: now(),
                outcome: .failed, reason: "changed-owner"
            )
            throw error
        }
        guard let claimed, claimed.requestSequence == sequence, claimed.attemptCount == expectedAttempt,
              claimed.state == .running else {
            try session.finish(terminal(event, .skipped, reason: .withdrawn, at: now()))
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: nil, finishedAt: now(),
                outcome: .skipped, reason: "withdrawn"
            )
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
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: event.startedAt, finishedAt: now(),
                outcome: outcome == .completed ? .prepared : .abandoned, reason: reason.rawValue
            )
            return
        }

        session.progress("Preparing", for: event.id)
        var cloudReport: WiltedCloudExecutionReport?
        // Written with the terminal outcome only for a run that started:
        // local once resolved local, cloud only after admission succeeds.
        var runLocation: WiltedWindowRecord.Location?
        do {
            let itemID = try ItemID(rawValue: episode.id)
            let guardForRun = BackgroundPreparationGuard(
                episodeID: itemID, attempt: attempt, stopRequested: session.cancellationCheck(for: event.id)
            )
            // Where this run transcribes is read now, from the setting this
            // process loads from its preferences, never from the queued
            // snapshot. The stored ticket and saved off-peak bytes are not
            // rewritten. Cloud with no config fails here, before any spend.
            let resolvedPolicy = try runPolicy(
                resolving: candidate.policy, settings: Self.loadAutomationSettings(from: preferences))
            if resolvedPolicy.unrecognizedTranscriptionModel == nil,
               resolvedPolicy.transcriptionModel != .cloud {
                runLocation = .local
            }
            // The same admission check the app's own runs pass, before any Cloud work.
            let cloudReservation = try await admitCloudSpend(
                policy: resolvedPolicy, episode: episode, opening: candidate.opening,
                holdsJobLock: cloudJobLock != nil, pipeline: pipeline, now: now())
            if cloudReservation != nil { runLocation = .cloud }
            let result: PodcastPreparationResult
            do {
                result = try await BackgroundPreparationGuard.$current.withValue(guardForRun) {
                    try await runBackgroundPipeline(
                        pipeline, episodeID: itemID, policy: resolvedPolicy,
                        attempt: attempt, session: session, eventID: event.id, store: store
                    )
                }
            } catch {
                cloudReport = await concludeCloudSpend(cloudReservation, episode: episode, attempt: attempt)
                throw error
            }
            cloudReport = await concludeCloudSpend(cloudReservation, episode: episode, attempt: attempt)
            let outcome = try await Self.recoverBackgroundEpisode(run, stopped: false, in: store)
            let eventOutcome: WiltedBackgroundHistory.Outcome = outcome == .completed ? .completed : .interrupted
            let reason: WiltedBackgroundHistory.Reason? = if outcome != .completed {
                .interrupted
            } else if result.adRemovalOutcome == "uncertain" || result.warning != nil {
                .originalKept
            } else {
                nil
            }
            let finishedAt = now()
            try session.finish(terminal(event, eventOutcome, reason: reason, at: finishedAt))
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: event.startedAt, finishedAt: finishedAt,
                outcome: outcome == .completed ? .prepared : .abandoned,
                reason: outcome == .completed ? nil : reason?.rawValue,
                transcriptionSeconds: outcome == .completed
                    ? max(0, finishedAt.timeIntervalSince(event.startedAt)) : nil,
                cloud: cloudReport, location: runLocation
            )
        } catch {
            let stopped = session.stopRequested(for: event.id)
            let outcome = try await Self.recoverBackgroundEpisode(run, stopped: stopped, in: store)
            let result: WiltedBackgroundHistory.Outcome
            let reason: WiltedBackgroundHistory.Reason?
            let windowOutcome: WiltedWindowRecord.Outcome
            let windowReason: String?
            if outcome == .completed {
                result = .completed
                reason = nil
                windowOutcome = .prepared
                windowReason = nil
            } else if outcome == .stopped {
                result = .stopped
                reason = session.isEnabled() ? .stoppedByUser : .disabled
                windowOutcome = .abandoned
                windowReason = reason?.rawValue
            } else if (error as? PodcastPreparationError)?.isLabellerWaiting == true
                        || (error as? PodcastPreparationError) == .workerStartupWaiting
                        || (error as? PodcastPreparationError) == .speechServiceWaiting {
                result = .waiting
                reason = .waitingForRetry
                windowOutcome = .skipped
                windowReason = reason?.rawValue
            } else {
                result = .failed
                reason = (error as? PodcastPreparationError) == .workerStartupInterrupted
                    ? .interrupted : .processingFailed
                windowOutcome = .failed
                windowReason = Self.windowFailureReason(for: error)
            }
            let finishedAt = now()
            try session.finish(terminal(event, result, reason: reason, at: finishedAt))
            await recordBackgroundWindowOutcome(
                candidate: candidate, startedAt: event.startedAt, finishedAt: finishedAt,
                outcome: windowOutcome, reason: windowReason,
                transcriptionSeconds: windowOutcome == .failed
                    ? max(0, finishedAt.timeIntervalSince(event.startedAt)) : nil,
                cloud: cloudReport, location: runLocation
            )
        }
    }

    private func recordBackgroundWindowOutcome(
        candidate: WiltedBackgroundPreparationCandidate,
        startedAt: Date?,
        finishedAt: Date,
        outcome: WiltedWindowRecord.Outcome,
        reason: String?,
        transcriptionSeconds: Double? = nil,
        cloud: WiltedCloudExecutionReport? = nil,
        location: WiltedWindowRecord.Location? = nil
    ) async {
        if let cloud {
            await WiltedOffPeakWindowWriters.recordEpisode(
                directory: libraryURL.deletingLastPathComponent(), opening: candidate.opening,
                itemID: candidate.episode.id, title: candidate.episode.title,
                startedAt: startedAt, finishedAt: finishedAt, outcome: outcome, failureReason: reason,
                transcriptionSeconds: transcriptionSeconds, cloudExecutionSeconds: cloud.seconds,
                estimatedUSD: WiltedCloudPricing.settledUSD(seconds: cloud.seconds), location: location
            )
            return
        }
        await Self.recordOffPeakWindowOutcome(
            directory: libraryURL.deletingLastPathComponent(),
            opening: candidate.opening,
            itemID: candidate.episode.id,
            title: candidate.episode.title,
            startedAt: startedAt,
            finishedAt: finishedAt,
            outcome: outcome,
            reason: reason,
            transcriptionSeconds: transcriptionSeconds,
            location: location
        )
    }

    private func backgroundCandidateIsCurrent(
        _ candidate: WiltedBackgroundPreparationCandidate,
        store: LocalLibraryStore,
        at now: Date
    ) async -> Bool {
        guard case let .offPeak(currentWindow) = Self.loadAutomationSettings(from: preferences).processingPolicy else {
            return false
        }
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
               current.requestedAt.date <= candidate.opening,
               current.nextEligibleAt.map({ $0.date <= candidate.opening }) ?? true,
               current.policySnapshot == candidate.ticket.policySnapshot,
               current.processingPolicy == candidate.ticket.processingPolicy,
               openingIsCurrent(candidate.opening, window: currentWindow, at: now) else {
                return false
            }
            guard let episode = try await store.podcastEpisode(for: itemID),
                  try await store.removalKind(for: itemID) == nil,
                  let subscription = try await store.subscription(for: episode.feedID), subscription.enabled,
                  try await store.cloudPreparationImportState(for: itemID) == .none,
                  try await store.requiresForcedRedownload(for: itemID) == false,
                  let download = try await store.download(for: itemID), download.status == .completed,
                  download.updatedAt.date <= candidate.opening,
                  let audioURL = download.localURL,
                  FileManager.default.fileExists(atPath: audioURL.path),
                  let contentHash = download.contentHash,
                  contentHash == candidate.member.contentHash else { return false }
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
                            Task { @MainActor in
                                session.progress(key, for: eventID)
                                self.observeCloudProgress(progress, for: episodeID.rawValue)
                            }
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
