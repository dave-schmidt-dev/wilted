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
        try await requireExclusiveCloudPreparationFeed(consent.feedID, store: store)
        let journal = try await store.preparationAuthorityJournalStore(for: consent.feedID)
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)
        let initial = try await store.capturePreparationAuthoritySnapshot(scope: scope, consent: consent)
        let activeScope = try await coordinator.beginOptIn(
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
        await bindCloudDelivery(to: activeScope)
        await refreshCloudLarder()
        return activeScope
    }

    /// Resumes a durable pre-activation journal after restart. The capture is
    /// rebound to that journal's exact epoch before the coordinator replays it.
    func resumeCloudPreparationAuthorityOptIn(
        consent: PreparationAuthorityFeedConsent,
        transport: any PreparationAuthorityTransport
    ) async throws -> PreparationAuthorityScope {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        try await requireExclusiveCloudPreparationFeed(consent.feedID, store: store)
        let journal = try await store.preparationAuthorityJournalStore(for: consent.feedID)
        guard let pending = try journal.load(),
              pending.phase == .drainingLocal || pending.phase == .preparingCloud else {
            throw PreparationAuthorityError.staleJournal
        }
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)
        let activeScope = try await coordinator.resumeOptIn(
            drainLocalWork: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.requireCurrentAuthorityStore(store)
                try await self.drainPodcastWorkForAuthority(episodeIDs: consent.episodeIDs)
            },
            captureStableSnapshot: {
                try await store.capturePreparationAuthoritySnapshot(scope: pending.scope, consent: consent)
            }
        )
        await bindCloudDelivery(to: activeScope)
        await refreshCloudLarder()
        return activeScope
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
        let delivery = cloudDelivery
        let capture = WiltedMacCloudHandbackCapture()
        let localScope = try await coordinator.returnToLocal { [weak self] snapshot in
            guard let self else { throw CancellationError() }
            try await self.applyCloudHandbackSnapshot(snapshot, store: store, delivery: delivery, capture: capture)
        }
        await completeCloudHandback(capture, localScope: localScope, store: store)
        return localScope
    }

    /// Restarts an interrupted or final-ack handback without editing its journal.
    func resumeCloudPreparationAuthorityHandback(
        feedID: ItemID,
        transport: any PreparationAuthorityTransport
    ) async throws -> PreparationAuthorityScope {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        let journal = try await store.preparationAuthorityJournalStore(for: feedID)
        let coordinator = PreparationAuthorityCoordinator(journal: journal, transport: transport)
        let delivery = cloudDelivery ?? cloudHandbackDelivery
        let capture = WiltedMacCloudHandbackCapture()
        let localScope = try await coordinator.resumeReturn { [weak self] snapshot in
            guard let self else { throw CancellationError() }
            try await self.applyCloudHandbackSnapshot(snapshot, store: store, delivery: delivery, capture: capture)
        }
        await completeCloudHandback(capture, localScope: localScope, store: store)
        return localScope
    }

    func confirmedCloudPreparationSupplement(for feedID: ItemID) async throws -> PreparationAuthoritySnapshot? {
        guard let store else { throw PreparationAuthorityError.activeAuthorityUnavailable }
        return try await store.confirmedPreparationAuthoritySnapshot(for: feedID)
    }

    func bindCloudDelivery(to scope: PreparationAuthorityScope) async {
        let previous = cloudDelivery
        if let factory = cloudDeliveryFactory {
            guard let next = factory(scope), next.scope == scope else {
                cloudDelivery = nil
                cloudAuthorityScope = nil
                return
            }
            if let previous, previous.scope != scope,
               previous.scope.ownerID == scope.ownerID,
               previous.scope.projectID == scope.projectID,
               previous.scope.producerID == scope.producerID,
               previous.scope.feedID == scope.feedID,
               previous.scope.epoch < scope.epoch,
               let snapshot = try? await previous.exportHandback() {
                do { try await next.adoptHandback(snapshot) }
                catch { cloudOperationMessage = "Saved cloud actions could not be carried into the new feed epoch." }
            }
            cloudDelivery = next
        } else if cloudDelivery?.scope != scope {
            cloudDelivery = nil
        }
        cloudAuthorityScope = cloudDelivery?.scope == scope ? scope : nil
    }

    private func requireExclusiveCloudPreparationFeed(
        _ feedID: ItemID, store: LocalLibraryStore
    ) async throws {
        for feed in try await store.podcastFeeds() where feed.itemID != feedID {
            let journal = try await store.preparationAuthorityJournalStore(for: feed.itemID)
            guard try journal.load() == nil else { throw PreparationAuthorityError.competingProducer }
        }
    }

    private static func cloudScope(
        _ cloud: PreparationAuthorityScope, advancesTo local: PreparationAuthorityScope
    ) -> Bool {
        cloud.ownerID == local.ownerID && cloud.projectID == local.projectID
            && cloud.producerID == local.producerID && cloud.feedID == local.feedID
            && cloud.protocolVersion == local.protocolVersion
            && cloud.epoch < Int.max && local.epoch == cloud.epoch + 1
    }

    private func applyCloudHandbackSnapshot(
        _ snapshot: PreparationAuthoritySnapshot,
        store: LocalLibraryStore,
        delivery: CloudDelivery?,
        capture: WiltedMacCloudHandbackCapture
    ) async throws {
        guard let delivery, delivery.scope == snapshot.scope else {
            try await store.validatePreparationAuthorityHandback(snapshot)
            return
        }
        // The server is frozen here. A failed intent send remains in the
        // durable outbox; the receipt scan must complete before Local resumes.
        _ = try? await delivery.refreshCatalog()
        _ = try? await delivery.deliverPendingIntents()
        _ = try await delivery.refreshReceipts()
        let handback = try await delivery.exportHandback()
        guard handback.scope == snapshot.scope else { throw CloudSessionError.rejectedOperation }

        let readyEntries: [(String, RevisionID)] = handback.catalog.entries.compactMap { entry in
            guard entry.state == .ready, let revisionID = entry.revisionID else { return nil }
            return (entry.entryID.rawValue, revisionID)
        }
        var readyByID = [String: RevisionID]()
        var ambiguousReadyIDs = Set<String>()
        for (entryID, revisionID) in readyEntries {
            guard !ambiguousReadyIDs.contains(entryID) else { continue }
            if let existing = readyByID[entryID], existing != revisionID {
                readyByID[entryID] = nil
                ambiguousReadyIDs.insert(entryID)
            } else {
                readyByID[entryID] = revisionID
            }
        }
        for record in snapshot.records {
            guard let episode = record.episode, episode.preparedRevisionID != nil
                    || readyByID[record.id] != nil || ambiguousReadyIDs.contains(record.id),
                  let entryID = try? ItemID(rawValue: record.id) else { continue }
            let catalogRevision = readyByID[record.id]
            let snapshotRevision = episode.preparedRevisionID.flatMap { try? RevisionID(rawValue: $0) }
            let revision = catalogRevision == snapshotRevision ? catalogRevision : nil
            try await store.reserveCloudPreparationImport(
                from: snapshot, entryID: entryID, revisionID: revision
            )
        }
        try await store.validatePreparationAuthorityHandback(snapshot)
        await capture.store(delivery: delivery, handback: handback, authority: snapshot)
    }

    private func completeCloudHandback(
        _ capture: WiltedMacCloudHandbackCapture,
        localScope: PreparationAuthorityScope,
        store: LocalLibraryStore
    ) async {
        cloudAuthorityScope = nil
        cloudCatalogSnapshot = nil
        cloudReceiptSnapshot = nil
        clearCloudLarderRows()
        cloudState.uncachedHandbackIDs.removeAll()
        cloudOperationMessage = nil
        guard let value = await capture.take() else {
            cloudOperationMessage = "Local feed authority was restored. Cloud handback data remains queued for review."
            return
        }
        cloudHandbackDelivery = value.delivery
        cloudHandbackAuthority = value.authority
        cloudHandbackSnapshot = value.handback

        let successor = cloudDeliveryFactory?(localScope)
        if let successor, successor.scope == localScope {
            cloudDelivery = successor
            do {
                try await successor.adoptHandback(value.handback)
                _ = try? await successor.deliverPendingIntents()
                let receipts = try await successor.refreshReceipts()
                cloudReceiptSnapshot = receipts
                cloudHandbackSnapshot = try await successor.exportHandback()
            } catch {
                cloudOperationMessage = "Local is active. Saved cloud actions remain on this Mac; resume cloud authority to retry delivery."
            }
        } else {
            cloudDelivery = value.delivery
        }

        await importHandbackRows(
            from: cloudHandbackSnapshot ?? value.handback,
            authority: value.authority,
            delivery: value.delivery,
            localScope: localScope,
            store: store
        )
        if self.store === store, successor?.scope != localScope,
           cloudState.uncachedHandbackIDs.isEmpty, cloudOperationMessage == nil {
            cloudOperationMessage = "Local is active. Cloud handback is saved on this Mac."
        }
    }

    func importHandbackRows(
        from handback: CloudHandbackSnapshot,
        authority: PreparationAuthoritySnapshot,
        delivery: CloudDelivery,
        localScope: PreparationAuthorityScope,
        store: LocalLibraryStore
    ) async {
        guard self.store === store,
              let feedID = try? ItemID(rawValue: handback.scope.feedID),
              handback.scope == localScope,
              Self.cloudScope(authority.scope, advancesTo: localScope) else { return }
        let hidden = handback.catalog.hiddenEntryIDs(
            receipts: handback.receipts, pending: handback.pendingIntents
        )
        do {
            let localEpisodes = try await store.podcastEpisodes(for: feedID)
            let rows = Dictionary(localEpisodes.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
            var imported = false
            var uncached = Set<String>()
            for entry in handback.catalog.orderedEntries {
                guard entry.state == .ready, !entry.isTombstone,
                      !hidden.contains(entry.entryID),
                      let revision = entry.revision,
                      authority.records.first(where: { $0.id == entry.entryID.rawValue })?
                        .episode?.preparedRevisionID == revision.revisionID.rawValue,
                      let episode = rows[entry.entryID],
                      self.store === store else { continue }
                let cached = try await delivery.cachedMedia(
                    entryID: entry.entryID, revisionID: revision.revisionID
                )
                guard self.store === store else { return }
                guard let cached else {
                    let stillHeld = try await store.hasUnresolvedCloudPreparationImport(for: entry.entryID)
                    guard self.store === store else { return }
                    if stillHeld { uncached.insert(entry.entryID.rawValue) }
                    continue
                }
                do {
                    imported = try await store.importVerifiedCloudRevision(
                        from: authority, localScope: localScope, episode: episode, cached: cached
                    ) || imported
                } catch {
                    // The pending import marker keeps this exact episode out
                    // of Local automation until the metadata or cache changes.
                    continue
                }
            }
            guard self.store === store, cloudAuthorityScope == nil else { return }
            cloudState.uncachedHandbackIDs = uncached
            guard imported else { return }
            let values = try await loadLibrary(from: store)
            guard self.store === store else { return }
            _ = applyEpisodes(values.episodes, allowsAutomaticAdmissions: false)
            articles = values.articles
            subscriptions = values.subscriptions
            await refreshPodcastQueueState()
        } catch {
            cloudOperationMessage = "Verified cloud media is waiting for matching local feed metadata."
        }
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
