import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

extension WiltedMacModel {
    /// Selects a supplemental row only from the exact verified cache entry
    /// named by the current catalog. This path never asks the Local producer
    /// to resolve or prepare the cloud revision.
    func startCloudPlayback(_ row: WiltedMacEpisode, isLarderIntent: Bool) {
        guard let delivery = cloudDelivery, let scope = cloudAuthorityScope,
              scope == delivery.scope, let playback,
              let itemID = try? ItemID(rawValue: row.id),
              let descriptor = cloudCatalogSnapshot?.entries.first(where: { $0.entryID.rawValue == row.id })?.revision,
              let cached = cloudCachedMedia[WiltedMacCloudRevisionKey(itemID, descriptor.revisionID)],
              cached.scope == scope, cached.entryID.rawValue == row.id,
              cached.revisionID == descriptor.revisionID,
              cached.sha256 == descriptor.sha256,
              cached.byteCount == descriptor.byteCount,
              cached.fileURL.isFileURL,
              FileManager.default.fileExists(atPath: cached.fileURL.path) else {
            playbackError = WiltedMacPlaybackCopy.missing
            return
        }
        let opening = "Opening \(row.title)…"
        playbackOperationStatus = opening
        issuePlaybackCommand(.select, pending: opening, target: row.id,
                             failureMessage: WiltedMacPlaybackCopy.missing) { [weak self] command in
            guard let self else { return }
            defer { if self.playbackOperationStatus == opening { self.playbackOperationStatus = nil } }
            do {
                self.refreshPlaybackReadout(shouldPublishNowPlaying: false)
                try self.ensureCurrentPlaybackCommand(command)
                if let outgoingID = playback.itemID, outgoingID != itemID {
                    await self.joinPlaybackCheckpoints()
                    if let outgoingRevision = playback.revisionID,
                       self.isCloudPlaybackRevision(outgoingID, outgoingRevision) {
                        try await self.persistCloudPlaybackProgress(for: playback)
                    }
                    try await playback.checkpoint()
                }
                try self.ensureCurrentPlaybackCommand(command)
                guard self.isCurrentCloudPlaybackRow(row.id, entryID: itemID,
                    revisionID: cached.revisionID, scope: scope, delivery: delivery) else {
                    throw CancellationError()
                }
                guard let verified = try await delivery.cachedMedia(
                    entryID: itemID, revisionID: cached.revisionID
                ), self.isCurrentCloudPlaybackRow(row.id, entryID: itemID,
                    revisionID: cached.revisionID, scope: scope, delivery: delivery),
                    verified.scope == scope, verified.entryID == itemID,
                    verified.revisionID == cached.revisionID,
                    verified.sha256 == descriptor.sha256,
                    verified.byteCount == descriptor.byteCount,
                    verified.manifestSHA256 == descriptor.manifestSHA256,
                    verified.fileURL.isFileURL,
                    FileManager.default.fileExists(atPath: verified.fileURL.path) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let revision = try AudioRevision(
                    itemID: verified.entryID, revisionID: verified.revisionID,
                    durationSeconds: Double(verified.durationMilliseconds) / 1_000,
                    byteCount: verified.byteCount, contentHash: verified.contentHash,
                    mediaType: verified.mediaType,
                    createdAt: Timestamp(Date(timeIntervalSince1970:
                        Double(verified.preparedAtMilliseconds) / 1_000)),
                    schemaVersion: LocalLibrarySchemaVersion.current.rawValue
                )
                try await playback.load(revision: revision, mediaURL: verified.fileURL)
                self.playbackCommands.trace.record(.loadCalled, token: command.token)
                try self.ensureNewestSelection(command)
                guard self.isCurrentCloudPlaybackRow(row.id, entryID: itemID,
                    revisionID: verified.revisionID, scope: scope, delivery: delivery) else {
                    throw CancellationError()
                }
                if let checkpoint = try await delivery.pendingPlaybackProgress().first(where: {
                    $0.entryID == verified.entryID && $0.revisionID == verified.revisionID
                }) {
                    guard self.isCurrentCloudPlaybackRow(row.id, entryID: itemID,
                        revisionID: verified.revisionID, scope: scope, delivery: delivery) else {
                        throw CancellationError()
                    }
                    try await playback.seek(to: checkpoint.position.positionSeconds, checkpointing: false)
                }
                try self.ensureNewestSelection(command)
                try self.startIfCurrent(playback, for: command)
                self.isPlaying = playback.isPlaying
                self.selectedArticleID = nil
                self.currentPodcastEpisodeID = row.id
                self.isPodcastPlayback = true
                self.isNowPlaying = true
                self.isLarderQueuePlayback = isLarderIntent
                self.currentTranscript = .unavailable
                self.refreshPlaybackReadout(shouldPublishNowPlaying: false)
                self.publishNowPlaying(force: true)
                self.requestPlaybackPresentation(itemID: itemID, includesCuts: false,
                                                 refreshQueue: false, traceToken: command.token)
                if self.isCurrentPlaybackCommand(command) { self.playbackError = nil }
            } catch {
                if !(error is WiltedMacPlaybackSuperseded) {
                    Self.playbackLog.error(
                        "Cloud playback failed: \(self.episodeLogContext(row.id), privacy: .public)"
                    )
                }
                throw error
            }
        }
    }

    func persistCloudPlaybackProgress(for controller: PlaybackController) async throws {
        guard let delivery = cloudDelivery, let itemID = controller.itemID,
              let revisionID = controller.revisionID,
              isCloudPlaybackRevision(itemID, revisionID),
              let cached = cloudCachedMedia[WiltedMacCloudRevisionKey(itemID, revisionID)],
              cached.scope == delivery.scope else { return }
        let position = try DevicePlaybackPosition(
            deviceID: libraryDeviceID(), entryID: itemID, revision: revisionID,
            positionSeconds: max(0, controller.livePositionSeconds),
            rate: Double(controller.playbackRate), isPlaying: false,
            epoch: cached.scope.epoch, publishedAt: Date()
        )
        _ = try await delivery.storePlaybackProgress(position)
    }

    /// Retains an incoming phone checkpoint even when the Local owner has not
    /// imported that episode yet. CloudDelivery's scoped ledger survives until
    /// the exact revision becomes a local row and the standard importer adopts it.
    func retainSupplementalPlaybackProgress(
        from records: LibraryDeviceRecords, deviceID: String, store: LocalLibraryStore
    ) async {
        guard let delivery = cloudDelivery, cloudAuthorityScope == delivery.scope,
              let scope = cloudAuthorityScope, let catalog = cloudCatalogSnapshot,
              catalog.scope == scope, self.store === store else { return }
        let candidates = HandoffPositionImport.candidates(records: records, localDeviceID: deviceID)
        for candidate in candidates {
            guard self.store === store, cloudDelivery === delivery,
                  cloudAuthorityScope == scope, cloudCatalogSnapshot?.scope == scope,
                  let entry = catalog.entries.first(where: {
                      $0.entryID == candidate.entryID && $0.state == .ready
                          && $0.revisionID == candidate.revision
                  }), let revision = entry.revision else { continue }
            do {
                if try await store.podcastEpisode(for: candidate.entryID) != nil { continue }
                guard self.store === store, cloudDelivery === delivery,
                      cloudAuthorityScope == scope else { return }
                let duration = Double(revision.durationMilliseconds) / 1_000
                let position = min(max(0, candidate.resumeSeconds), duration)
                guard position.isFinite, position > 0 else { continue }
                let checkpoint = try DevicePlaybackPosition(
                    deviceID: candidate.sourceDeviceID, entryID: candidate.entryID,
                    revision: candidate.revision, positionSeconds: position, rate: 1,
                    isPlaying: false, epoch: candidate.epoch, publishedAt: candidate.observedAt
                )
                _ = try await delivery.storePlaybackProgress(checkpoint)
            } catch {
                // The CloudKit record remains authoritative and the next sync round retries.
            }
        }
    }

    func isCloudPlaybackRevision(_ entryID: ItemID, _ revisionID: RevisionID) -> Bool {
        guard playback?.itemID == entryID, playback?.revisionID == revisionID else { return false }
        return cloudCachedMedia[WiltedMacCloudRevisionKey(entryID, revisionID)] != nil
    }

    private func isCurrentCloudPlaybackRow(
        _ episodeID: String, entryID: ItemID, revisionID: RevisionID,
        scope: PreparationAuthorityScope, delivery: CloudDelivery
    ) -> Bool {
        guard cloudDelivery === delivery, cloudAuthorityScope == scope, delivery.scope == scope,
              cloudLarderRows[episodeID] != nil, !cloudHiddenEpisodeIDs.contains(episodeID) else { return false }
        return cloudCatalogSnapshot?.entries.contains(where: {
            $0.entryID == entryID && $0.revisionID == revisionID && $0.state == .ready && !$0.isTombstone
        }) == true
    }
}
