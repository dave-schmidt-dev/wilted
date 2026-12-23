import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

/// The owner's 30-day Google Cloud spending limit, as the Settings control edits it.
extension WiltedMacModel {
    /// What the stepper in Settings moves by, in US dollars.
    static let cloudRollingCapStep = 1.00
    /// The same bounds `WiltedAutomationSettings.updatingCloudCaps` accepts.
    static let cloudCapRange = 0.0...1_000.0

    /// Saves a new 30-day Cloud spending limit. A value that is not a finite,
    /// non-negative amount keeps the current limit. The limit is part of the
    /// readiness digest, so a change reruns the Cloud checks.
    func setCloudCaps(rollingUSD: Double? = nil) {
        updateAutomationSettings { $0.updatingCloudCaps(rollingUSD: rollingUSD) }
#if canImport(WiltedProducer)
        let caps = automationSettings.cloudSpendCaps
        if let tracker = cloudPrepareTrackerStorage {
            Task { await tracker.updateCaps(caps) }
        }
#endif
    }
}

#if canImport(WiltedProducer)
/// The Cloud job lock a run takes before it claims its work (`cloud-job.lock`).
extension WiltedMacModel {
    /// How long a Cloud run that found the job lock busy waits before it asks to
    /// be started again.
    static let cloudBusyRetryDelay: Duration = .seconds(300)

    enum CloudJobLockOutcome {
        /// The run is not a Cloud run, so there is nothing to lock.
        case notNeeded
        /// The lock is held; release it when the whole job has been concluded.
        case held(WiltedCloudJobLock)
        /// Another process kept the lock for the whole wait. Nothing was started.
        case busy
        /// The run was cancelled while it waited.
        case cancelled
    }

    /// Takes the cross-process Cloud job lock when `settings` select Google Cloud
    /// and the snapshot is not a local Cloud-limit takeover, waiting at most
    /// `WiltedCloudJobLock.waitLimit`. A lock file that cannot be used counts as
    /// busy: the run stays queued and no Cloud job starts.
    func takeCloudJobLock(
        settings: WiltedAutomationSettings, policy: PodcastPreparationPolicySnapshot? = nil,
        waitLimit: TimeInterval = WiltedCloudJobLock.waitLimit
    ) async -> CloudJobLockOutcome {
        guard settings.transcriptionModel.isCloud, policy?.isCloudLimitTakeover != true else { return .notNeeded }
        do {
            return .held(try await WiltedCloudJobLock.acquire(
                directory: libraryURL.deletingLastPathComponent(), waitLimit: waitLimit))
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .busy
        }
    }

    /// The foreground run's step before it claims its ticket. Takes the Cloud job
    /// lock when Google Cloud is selected. `proceed` is false when the run must
    /// stop here: it was parked to retry (lock busy) or cancelled, and its window
    /// record is already written. Otherwise `lock` (nil for a local run) is held
    /// until the caller releases it.
    func lockForCloudRun(
        _ episode: WiltedMacEpisode, requestSequence: Int, processing: WiltedAutomationProcessingPolicy,
        snapshot: PodcastPreparationPolicySnapshot, preservesReady: Bool, windowRecord: WiltedOffPeakEpisodeRecord
    ) async -> (proceed: Bool, lock: WiltedCloudJobLock?) {
        switch await takeCloudJobLock(settings: automationSettings, policy: snapshot) {
        case .notNeeded:
            return (true, nil)
        case let .held(lock):
            return (true, lock)
        case .busy:
            await deferBusyCloudPreparation(
                episode, requestSequence: requestSequence, processing: processing, snapshot: snapshot)
            await windowRecord.finish(.skipped, reason: "cloud-busy", finishedAt: Date())
        case .cancelled:
            markPreparationCancelled(episode.id, again: preservesReady)
            await recordWorkTicketTransition(
                kind: .podcastPreparation, subjectID: episode.id, requestSequence: requestSequence, state: .cancelled)
            await windowRecord.finish(.abandoned, reason: "cancelled", finishedAt: Date())
        }
        return (false, nil)
    }

    /// Puts a Cloud run that found the job lock busy back in the queue, ahead of
    /// anything newer, and asks to be started again in `cloudBusyRetryDelay`.
    /// The ticket was never claimed, so it is still pending or deferred. The
    /// retry starts it only while Google Cloud is still selected; otherwise it is
    /// left queued for the ordinary path.
    func deferBusyCloudPreparation(
        _ episode: WiltedMacEpisode, requestSequence: Int,
        processing: WiltedAutomationProcessingPolicy, snapshot: PodcastPreparationPolicySnapshot
    ) async {
        guard let store,
              let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episode.id),
              ticket.requestSequence == requestSequence,
              ticket.state == .pending || ticket.state == .deferred else { return }
        parkAdmittedPreparation(episode, ticket: ticket, processing: processing, snapshot: snapshot)
        podcastOperationMessage = "\(episode.title): another Cloud job is running. Wilted will try again."
        armCloudBusyRetry(for: episode.id)
    }

    /// Arms one retry that restarts the deferred Cloud preparations.
    func armCloudBusyRetry(for episodeID: String, after delay: Duration = WiltedMacModel.cloudBusyRetryDelay) {
        guard !isClosingTemporaryState else { return }
        preparationRetryTimers[episodeID]?.cancel()
        preparationRetryTimers[episodeID] = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !self.isClosingTemporaryState else { return }
            self.preparationRetryTimers[episodeID] = nil
            guard self.automationSettings.transcriptionModel.isCloud else { return }
            await self.startDeferredPreparationsForCloud()
        }
    }
}
#endif
