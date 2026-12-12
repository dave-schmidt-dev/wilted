import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedLibrary
import WiltedProducer

extension WiltedMacModel {
    /// Starts the opt-in through the same store, consent, and journal used by
    /// Local admission. Production stores reject journal writes before the
    /// injected transport can receive a request.
    func beginCloudPreparationAuthority(
        scope: PreparationAuthorityScope,
        consent: PreparationAuthorityFeedConsent,
        transport: any PreparationAuthorityTransport
    ) async throws -> PreparationAuthorityScope {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        let journal = try await store.preparationAuthorityJournalStore(for: consent.feedID)
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)
        let initial = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
        return try await coordinator.beginOptIn(
            snapshot: initial,
            drainLocalWork: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.requireCurrentAuthorityStore(store)
                try await self.drainPodcastWorkForAuthority(episodeIDs: consent.episodeIDs)
            },
            captureStableSnapshot: {
                try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
            }
        )
    }

    /// Resumes a durable pre-activation journal after restart. The capture is
    /// rebound to that journal's exact epoch before the coordinator replays it.
    func resumeCloudPreparationAuthorityOptIn(
        consent: PreparationAuthorityFeedConsent,
        transport: any PreparationAuthorityTransport
    ) async throws -> PreparationAuthorityScope {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        let journal = try await store.preparationAuthorityJournalStore(for: consent.feedID)
        guard let pending = try journal.load(),
              pending.phase == .drainingLocal || pending.phase == .preparingCloud else {
            throw PreparationAuthorityError.staleJournal
        }
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)
        return try await coordinator.resumeOptIn(
            drainLocalWork: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.requireCurrentAuthorityStore(store)
                try await self.drainPodcastWorkForAuthority(episodeIDs: consent.episodeIDs)
            },
            captureStableSnapshot: {
                try await store.capturePreparationAuthoritySnapshot(scope: pending.scope, consent: consent)
            }
        )
    }

    /// Freezes the current cloud epoch, validates the returned identities
    /// against the Producer store, then lets the journal persist supplemental
    /// state only after the server confirms Local.
    func returnCloudPreparationAuthorityToLocal(
        feedID: ItemID,
        transport: any PreparationAuthorityTransport
    ) async throws -> PreparationAuthorityScope {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        let journal = try await store.preparationAuthorityJournalStore(for: feedID)
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)
        return try await coordinator.returnToLocal { snapshot in
            try await store.validatePreparationAuthorityHandback(snapshot)
        }
    }

    /// Restarts an interrupted or final-ack handback without editing its journal.
    func resumeCloudPreparationAuthorityHandback(
        feedID: ItemID,
        transport: any PreparationAuthorityTransport
    ) async throws -> PreparationAuthorityScope {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        let journal = try await store.preparationAuthorityJournalStore(for: feedID)
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)
        return try await coordinator.resumeReturn { snapshot in
            try await store.validatePreparationAuthorityHandback(snapshot)
        }
    }

    func confirmedCloudPreparationSupplement(for feedID: ItemID) async throws -> PreparationAuthoritySnapshot? {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        return try await store.confirmedPreparationAuthoritySnapshot(for: feedID)
    }

    private func requireCurrentAuthorityStore(_ expected: LocalLibraryStore) throws {
        guard store === expected else { throw CancellationError() }
    }

    private func drainPodcastWorkForAuthority(episodeIDs: Set<ItemID>) async throws {
        let selectedIDs = Set(episodeIDs.map(\.rawValue))
        // The journal is already frozen before this wait. Two bounded passes
        // drain work registered at entry and catch a completion callback that
        // was already queued when the first snapshot was taken.
        for _ in 0..<2 {
            try Task.checkCancellation()
            var downloads: [(id: String, task: Task<PodcastDownloadResult, Error>)] = []
            var preparations: [(id: String, task: Task<Void, Never>)] = []
            var restores: [(id: String, task: Task<Void, Never>)] = []
            for id in selectedIDs.sorted() {
                if let task = podcastDownloadTasks[id] {
                    downloads.append((id, task))
                }
                if let task = podcastPreparationTasks[id] {
                    preparations.append((id, task))
                }
                if let task = podcastRestoreTasks[id] {
                    restores.append((id, task))
                }
            }
            guard !downloads.isEmpty || !preparations.isEmpty || !restores.isEmpty else {
                return
            }
            for entry in downloads {
                do { _ = try await entry.task.value }
                catch {
                    if podcastDownloadTasks[entry.id] == entry.task {
                        podcastDownloadTasks[entry.id] = nil
                    }
                    throw error
                }
                if podcastDownloadTasks[entry.id] == entry.task {
                    podcastDownloadTasks[entry.id] = nil
                    clearDownloadTerminationInterruption(entry.id)
                }
                try Task.checkCancellation()
            }
            for entry in preparations {
                await entry.task.value
                if podcastPreparationTasks[entry.id] == entry.task {
                    podcastPreparationTasks[entry.id] = nil
                }
                try Task.checkCancellation()
            }
            for entry in restores {
                await entry.task.value
                if podcastRestoreTasks[entry.id] == entry.task {
                    podcastRestoreTasks[entry.id] = nil
                }
                try Task.checkCancellation()
            }
        }
        try Task.checkCancellation()
        guard !selectedIDs.contains(where: {
            podcastDownloadTasks[$0] != nil || podcastPreparationTasks[$0] != nil || podcastRestoreTasks[$0] != nil
        }) else { throw PreparationAuthorityError.activeAuthorityUnavailable }
    }
}
#endif
