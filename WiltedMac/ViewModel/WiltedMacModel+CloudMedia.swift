import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

extension WiltedMacModel {
    /// Starts the user's explicit verified cloud media request. It never
    /// enters the Local download coordinator or automatic preparation queue.
    func downloadCloudEpisode(_ episode: WiltedMacEpisode) {
        guard !isClosingTemporaryState, isCloudLarderEpisode(episode.id),
              cloudDownloadTasks[episode.id] == nil,
              let delivery = cloudDelivery, cloudAuthorityScope == delivery.scope,
              let entryID = try? ItemID(rawValue: episode.id),
              let revisionID = cloudCatalogSnapshot?.entries.first(where: { $0.entryID == entryID })?.revisionID,
              let current = cloudLarderRows[episode.id], current.downloadState != .completed else { return }
        let token = UUID()
        cloudDownloadTokens[episode.id] = token
        cloudDownloadProgress[episode.id] = WiltedMacCloudDownloadProgress(receivedBytes: 0, totalBytes: 0)
        podcastOperationMessage = nil
        updateCloudRow(episode.id) { $0.downloadState = .queued }
        cloudOperationMessage = "Downloading prepared audio for \(episode.title)…"
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishCloudDownload(episode.id, token: token) }
            do {
                let cached = try await delivery.download(entryID: entryID, revisionID: revisionID) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.applyCloudDownloadProgress(progress, entryID: entryID, token: token)
                    }
                }
                guard !Task.isCancelled, self.cloudDownloadTokens[episode.id] == token,
                      self.cloudDelivery === delivery,
                      self.cloudAuthorityScope == delivery.scope,
                      cached.scope == delivery.scope,
                      cached.entryID == entryID, cached.revisionID == revisionID,
                      self.cloudCatalogSnapshot?.entries.contains(where: {
                          $0.entryID == entryID && $0.revisionID == revisionID && $0.state == .ready
                      }) == true else { throw CancellationError() }
                self.cloudCachedMedia[WiltedMacCloudRevisionKey(entryID, revisionID)] = cached
                self.updateCloudRow(episode.id) {
                    $0.downloadState = .completed
                    $0.preparationState = .prepared(summary: "Prepared in cloud")
                    $0.playableDurationSeconds = cached.durationMilliseconds > 0
                        ? Double(cached.durationMilliseconds) / 1_000 : nil
                    $0.isReadyMediaAvailable = true
                }
                self.cloudOperationMessage = "Prepared audio is ready to play."
            } catch is CancellationError {
                guard self.isCurrentCloudDownload(
                    episodeID: episode.id, entryID: entryID, revisionID: revisionID,
                    delivery: delivery, token: token
                ) else { return }
                self.updateCloudRow(episode.id) { $0.downloadState = .notDownloaded }
                self.cloudOperationMessage = "Cloud download cancelled; the verified cache was kept."
            } catch {
                guard self.isCurrentCloudDownload(
                    episodeID: episode.id, entryID: entryID, revisionID: revisionID,
                    delivery: delivery, token: token
                ) else { return }
                self.updateCloudRow(episode.id) { $0.downloadState = .failed }
                self.cloudOperationMessage = "Prepared audio could not be downloaded. Retry when connected."
            }
        }
        cloudDownloadTasks[episode.id] = task
    }

    func cancelCloudDownload(_ episodeID: String) {
        cloudDownloadTasks[episodeID]?.cancel()
    }

    private func applyCloudDownloadProgress(
        _ progress: CloudMediaTransferProgress, entryID: ItemID, token: UUID
    ) {
        let id = entryID.rawValue
        guard cloudDownloadTokens[id] == token,
              let row = cloudLarderRows[id] else { return }
        cloudDownloadProgress[id] = WiltedMacCloudDownloadProgress(
            receivedBytes: progress.receivedBytes, totalBytes: progress.totalBytes
        )
        var updated = row
        updated.downloadState = .downloading(
            received: progress.receivedBytes, expected: progress.totalBytes
        )
        cloudLarderRows[id] = updated
    }

    private func finishCloudDownload(_ episodeID: String, token: UUID) {
        guard cloudDownloadTokens[episodeID] == token else { return }
        cloudDownloadTasks[episodeID] = nil
        cloudDownloadTokens[episodeID] = nil
        cloudDownloadProgress[episodeID] = nil
    }

    private func isCurrentCloudDownload(
        episodeID: String, entryID: ItemID, revisionID: RevisionID,
        delivery: CloudDelivery, token: UUID
    ) -> Bool {
        cloudDownloadTokens[episodeID] == token
            && cloudDelivery === delivery
            && cloudAuthorityScope == delivery.scope
            && cloudCatalogSnapshot?.entries.contains(where: {
                $0.entryID == entryID && $0.revisionID == revisionID && $0.state == .ready && !$0.isTombstone
            }) == true
            && cloudLarderRows[episodeID] != nil
    }

    private func updateCloudRow(_ episodeID: String, _ update: (inout WiltedMacEpisode) -> Void) {
        guard var row = cloudLarderRows[episodeID] else { return }
        update(&row)
        cloudLarderRows[episodeID] = row
    }
}
