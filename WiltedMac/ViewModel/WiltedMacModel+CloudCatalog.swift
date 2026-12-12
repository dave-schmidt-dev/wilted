import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

enum WiltedMacCloudCatalogStatus {
    static let checkingSavedMedia = "Checking saved cloud downloads…"
}

extension WiltedMacModel {
    /// Rebinds an injected delivery to the durable active journal after launch.
    /// A Local-only model has no factory and performs no cloud I/O.
    func restoreCloudLarderIfOwned() async {
        guard !isClosingTemporaryState, cloudDelivery != nil || cloudDeliveryFactory != nil,
              let store, store === self.store else { return }
        do {
            var active: [(PreparationAuthorityJournal, CloudDelivery)] = []
            var pending = [PreparationAuthorityJournal]()
            for feed in try await store.podcastFeeds() {
                guard !isClosingTemporaryState, self.store === store else { return }
                let journal = try await store.preparationAuthorityJournalStore(for: feed.itemID)
                guard let current = try journal.load() else { continue }
                if current.phase == .activeCloud {
                    guard let delivery = cloudDelivery?.scope == current.scope
                        ? cloudDelivery : cloudDeliveryFactory?(current.scope),
                          delivery.scope == current.scope else { continue }
                    active.append((current, delivery))
                } else {
                    pending.append(current)
                }
            }
            guard pending.isEmpty, active.count <= 1 else {
                cloudCatalogMessage = "Cloud Larder is paused because more than one feed needs an authority decision."
                clearCloudLarder()
                return
            }
            if let (journal, delivery) = active.first {
                cloudDelivery = delivery
                cloudAuthorityScope = journal.scope
                await refreshCloudLarder()
                return
            }
            clearCloudLarder()
            await restoreLocalCloudHandbackIfOwned(store: store)
        } catch {
            cloudCatalogMessage = "Cloud Larder is unavailable while authority is being checked."
        }
    }

    private func restoreLocalCloudHandbackIfOwned(store: LocalLibraryStore) async {
        guard let factory = cloudDeliveryFactory else { return }
        do {
            var candidates: [(localScope: PreparationAuthorityScope,
                              authority: PreparationAuthoritySnapshot,
                              previous: CloudDelivery,
                              handback: CloudHandbackSnapshot,
                              successor: CloudDelivery)] = []
            for feed in try await store.podcastFeeds() {
                guard self.store === store, !isClosingTemporaryState else { return }
                let journal = try await store.preparationAuthorityJournalStore(for: feed.itemID)
                guard let localScope = try journal.confirmedLocalScope(), localScope.epoch > 0,
                      let authority = try await store.confirmedPreparationAuthoritySnapshot(for: feed.itemID),
                      authority.scope.feedID == feed.itemID.rawValue,
                      authority.scope.epoch < Int.max,
                      authority.scope.epoch + 1 == localScope.epoch else { continue }
                let previousScope = try PreparationAuthorityScope(
                    ownerID: localScope.ownerID, projectID: localScope.projectID,
                    producerID: localScope.producerID, feedID: localScope.feedID,
                    epoch: localScope.epoch - 1, protocolVersion: localScope.protocolVersion
                )
                let previous = factory(previousScope)
                guard let previous, previous.scope == previousScope else { continue }
                let handback = try await previous.exportHandback()
                let successor = factory(localScope)
                guard let successor, successor.scope == localScope else { continue }
                candidates.append((localScope, authority, previous, handback, successor))
            }
            guard candidates.count <= 1 else {
                cloudCatalogMessage = "Saved cloud handback is paused because more than one feed needs review."
                clearCloudLarder()
                return
            }
            guard let candidate = candidates.first else { return }
            try await candidate.successor.adoptHandback(candidate.handback)
            cloudHandbackDelivery = candidate.previous
            cloudHandbackAuthority = candidate.authority
            cloudDelivery = candidate.successor
            cloudReceiptSnapshot = try await candidate.successor.cachedReceipts()
            cloudHandbackSnapshot = try await candidate.successor.exportHandback()
            guard self.store === store, !isClosingTemporaryState else { return }
            await importCachedCloudRevisionsAfterRelaunch(
                handback: cloudHandbackSnapshot ?? candidate.handback,
                authority: candidate.authority, delivery: candidate.previous,
                localScope: candidate.localScope, store: store
            )
        } catch {
            cloudOperationMessage = "Saved cloud handback remains on this Mac and will retry after an explicit recovery."
        }
    }

    private func importCachedCloudRevisionsAfterRelaunch(
        handback: CloudHandbackSnapshot,
        authority: PreparationAuthoritySnapshot,
        delivery: CloudDelivery,
        localScope: PreparationAuthorityScope,
        store: LocalLibraryStore
    ) async {
        await importHandbackRows(
            from: handback, authority: authority, delivery: delivery,
            localScope: localScope, store: store
        )
    }

    /// Refreshes the supplemental catalog only while this Mac still owns the
    /// exact active cloud epoch. A valid cached projection remains usable when
    /// the transport is offline.
    func refreshCloudLarder() async {
        guard let store, let delivery = cloudDelivery,
              let feedID = try? ItemID(rawValue: delivery.scope.feedID),
              !isClosingTemporaryState else {
            clearCloudLarder()
            return
        }
        do {
            let journal = try await store.preparationAuthorityJournalStore(for: feedID)
            guard let current = try journal.load(), current.phase == .activeCloud,
                  current.scope == delivery.scope, cloudDelivery === delivery,
                  store === self.store else {
                clearCloudLarder()
                return
            }
            cloudAuthorityScope = current.scope
        } catch {
            cloudCatalogMessage = "Cloud Larder is unavailable while authority is being checked."
            clearCloudLarderRows()
            return
        }

        do {
            let snapshot: CloudCatalogSnapshot
            let refreshedFromServer: Bool
            do {
                snapshot = try await delivery.refreshCatalog()
                refreshedFromServer = true
                cloudCatalogMessage = nil
            } catch {
                snapshot = try await delivery.cachedCatalog()
                refreshedFromServer = false
                cloudCatalogMessage = "Showing the last verified cloud list. Refresh when connected."
            }
            guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope,
                  store === self.store, snapshot.scope == delivery.scope,
                  snapshot.feedID?.rawValue == delivery.scope.feedID else {
                throw CloudSessionError.rejectedOperation
            }
            var receipts: CloudReceiptSnapshot
            if refreshedFromServer {
                do {
                    _ = try await delivery.deliverPendingIntents()
                    guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope,
                          store === self.store else { throw CloudSessionError.rejectedOperation }
                    receipts = try await delivery.refreshReceipts()
                    guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope,
                          store === self.store else { throw CloudSessionError.rejectedOperation }
                    let pending = try await delivery.pendingIntents()
                    guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope,
                          store === self.store else { throw CloudSessionError.rejectedOperation }
                    if pending.isEmpty,
                       (cloudOperationMessage?.hasPrefix("Saved on this Mac.") == true
                        || cloudOperationMessage == "Cloud actions stay saved on this Mac. Retry to check delivery.") {
                        cloudOperationMessage = nil
                    }
                } catch {
                    receipts = try await delivery.cachedReceipts()
                    cloudOperationMessage = "Cloud actions stay saved on this Mac. Retry to check delivery."
                }
            } else {
                receipts = try await delivery.cachedReceipts()
            }
            guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope,
                  store === self.store else { throw CloudSessionError.rejectedOperation }
            cloudReceiptSnapshot = receipts
            let pending = try await delivery.pendingIntents()
            guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope,
                  store === self.store else { throw CloudSessionError.rejectedOperation }
            let previousSnapshot = cloudCatalogSnapshot
            let savedCatalogMessage = cloudCatalogMessage
            let checksSavedMedia = previousSnapshot?.scope != snapshot.scope
                && snapshot.orderedEntries.contains { $0.state == .ready && !$0.isTombstone }
            if checksSavedMedia { cloudCatalogMessage = WiltedMacCloudCatalogStatus.checkingSavedMedia }
            cloudCatalogSnapshot = snapshot
            applyCloudVisibility(receipts: receipts.receipts, pending: pending)
            try await rebuildCloudLarderRows(from: snapshot, previous: previousSnapshot, delivery: delivery)
            if checksSavedMedia,
               cloudCatalogMessage == WiltedMacCloudCatalogStatus.checkingSavedMedia {
                cloudCatalogMessage = savedCatalogMessage
            }
        } catch {
            cloudCatalogMessage = "The verified cloud list could not be read."
            clearCloudLarderRows()
        }
    }

    func isCloudLarderEpisode(_ episodeID: String) -> Bool {
        cloudLarderRows[episodeID] != nil
    }

    func cloudLarderEpisode(_ episodeID: String) -> WiltedMacEpisode? {
        cloudLarderRows[episodeID]
    }

    var cloudLarderEpisodeIDs: [String] {
        guard let snapshot = cloudCatalogSnapshot else { return [] }
        let localIDs = Set(episodes.map(\.id))
        return snapshot.orderedEntries.compactMap { entry in
            let id = entry.entryID.rawValue
            guard entry.state == .ready, !entry.isTombstone,
                  !localIDs.contains(id), !cloudHiddenEpisodeIDs.contains(id),
                  cloudLarderRows[id] != nil else { return nil }
            return id
        }
    }

    /// A verified active-cloud tombstone may hide its own feed's Local row in
    /// the Larder projection. It never deletes the Producer-owned record.
    var cloudSuppressedLocalEpisodeIDs: Set<String> {
        guard let scope = cloudAuthorityScope, let snapshot = cloudCatalogSnapshot,
              snapshot.scope == scope else { return [] }
        let hidden = Set(snapshot.entries.compactMap { entry -> String? in
            guard entry.isTombstone || cloudHiddenEpisodeIDs.contains(entry.entryID.rawValue) else { return nil }
            return entry.entryID.rawValue
        })
        return Set(episodes.compactMap { episode in
            episode.feedID == scope.feedID && hidden.contains(episode.id) ? episode.id : nil
        })
    }

    private func rebuildCloudLarderRows(
        from snapshot: CloudCatalogSnapshot, previous: CloudCatalogSnapshot?, delivery: CloudDelivery
    ) async throws {
        let localIDs = Set(episodes.map(\.id))
        for (episodeID, task) in cloudDownloadTasks {
            let entryID = try? ItemID(rawValue: episodeID)
            let activeRevision = snapshot.entries.first(where: { $0.entryID == entryID })?.revisionID
            let oldRevision = previous?.entries.first(where: { $0.entryID == entryID })?.revisionID
            if localIDs.contains(episodeID) || activeRevision == nil || activeRevision != oldRevision {
                task.cancel()
                cloudDownloadTasks[episodeID] = nil
                cloudDownloadTokens[episodeID] = nil
                cloudDownloadProgress[episodeID] = nil
            }
        }
        var rows: [String: WiltedMacEpisode] = [:]
        var media: [WiltedMacCloudRevisionKey: CloudCachedMedia] = [:]
        let subscription = subscriptions.first { $0.id == snapshot.scope.feedID }
        for item in snapshot.orderedEntries {
            guard item.state == .ready, !item.isTombstone,
                  !localIDs.contains(item.entryID.rawValue),
                  !cloudHiddenEpisodeIDs.contains(item.entryID.rawValue),
                  let revision = item.revision, let title = item.title else { continue }
            let key = WiltedMacCloudRevisionKey(item.entryID, revision.revisionID)
            let prior = previous?.scope == snapshot.scope ? cloudCachedMedia[key] : nil
            let cached = try await delivery.presentationCachedMedia(
                entryID: item.entryID, revisionID: revision.revisionID, reusing: prior
            )
            guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope else {
                throw CloudSessionError.rejectedOperation
            }
            if let cached { media[key] = cached }
            let publishedAt = item.publishedAtMilliseconds.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
            let sourceDuration = item.durationMilliseconds.map { Double($0) / 1_000 }
            let preparedDuration = Double(revision.durationMilliseconds) / 1_000
            var row = WiltedMacEpisode(
                id: item.entryID.rawValue, title: title,
                feedTitle: subscription?.title ?? "Cloud Larder",
                summary: cached == nil ? "Prepared audio is ready to download." : "Prepared in cloud.",
                artworkURL: nil,
                releasedAt: publishedAt ?? .distantPast,
                publishedAt: publishedAt,
                sourceDurationSeconds: sourceDuration,
                playableDurationSeconds: cached == nil ? nil : preparedDuration,
                durationSeconds: preparedDuration,
                playbackSeconds: 0,
                downloadState: cached == nil ? .notDownloaded : .completed,
                preparationState: cached == nil ? .notPrepared : .prepared(summary: "Prepared in cloud"),
                isReadyMediaAvailable: cached != nil,
                feedID: snapshot.scope.feedID,
                podcastChapters: revision.chapters.map {
                    WiltedMacChapter(title: $0.title, startSeconds: $0.startSeconds)
                }
            )
            if cached == nil,
               previous?.entries.first(where: { $0.entryID == item.entryID })?.revisionID == revision.revisionID,
               let current = cloudLarderRows[item.entryID.rawValue] {
                if let progress = cloudDownloadProgress[item.entryID.rawValue],
                   cloudDownloadTasks[item.entryID.rawValue] != nil {
                    row.downloadState = .downloading(
                        received: progress.receivedBytes, expected: progress.totalBytes
                    )
                } else if cloudDownloadTasks[item.entryID.rawValue] != nil {
                    row.downloadState = .queued
                } else if current.downloadState == .failed || current.downloadState == .cancelled {
                    row.downloadState = current.downloadState
                }
            }
            rows[row.id] = row
        }
        if let itemID = playback?.itemID, let revisionID = playback?.revisionID,
           let current = cloudCachedMedia[WiltedMacCloudRevisionKey(itemID, revisionID)] {
            media[WiltedMacCloudRevisionKey(itemID, revisionID)] = current
        }
        guard cloudDelivery === delivery, cloudAuthorityScope == delivery.scope else {
            throw CloudSessionError.rejectedOperation
        }
        cloudCachedMedia = media
        cloudLarderRows = rows
    }

    func clearCloudLarder() {
        cloudAuthorityScope = nil
        cloudCatalogSnapshot = nil
        cloudReceiptSnapshot = nil
        cloudHiddenEpisodeIDs.removeAll()
        clearCloudLarderRows()
    }

    func clearCloudLarderRows() {
        for task in cloudDownloadTasks.values { task.cancel() }
        cloudDownloadTasks.removeAll()
        cloudDownloadTokens.removeAll()
        cloudLarderRows.removeAll()
        if let itemID = playback?.itemID, let revisionID = playback?.revisionID {
            let key = WiltedMacCloudRevisionKey(itemID, revisionID)
            cloudCachedMedia = cloudCachedMedia.filter { $0.key == key }
        } else {
            cloudCachedMedia.removeAll()
        }
        cloudDownloadProgress.removeAll()
    }
}
