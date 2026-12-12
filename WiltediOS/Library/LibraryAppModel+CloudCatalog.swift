import Foundation
import WiltedDomain
import WiltedLibrary

extension LibraryAppModel {
    /// Only the explicit pairing to this current library owner admits its cloud projection.
    var cloudCatalogIsCurrent: Bool {
        guard !accountQuarantined, let owner = outboxState.ownerToken,
              let delivery = cloudState.delivery,
              cloudState.isBound(to: owner, delivery: delivery),
              cloudState.catalog?.scope == delivery.scope else { return false }
        return true
    }

    var cloudReadyItemIDs: Set<ItemID> {
        cloudCatalogIsCurrent
            ? cloudState.readyItemIDs.subtracting(Set(decisionContent.queue.map(\.entryID)))
            : []
    }

    var cloudSupplementalRows: [LibraryRow] {
        guard cloudCatalogIsCurrent else { return [] }
        return cloudSupplementalRows(hiddenEntryIDs: cloudState.hiddenCloudEntryIDs)
    }

    private func cloudSupplementalRows(hiddenEntryIDs: Set<ItemID>) -> [LibraryRow] {
        guard cloudCatalogIsCurrent, let snapshot = cloudState.catalog else { return [] }
        let feedID = try? ItemID(rawValue: snapshot.scope.feedID)
        let showTitle = feedID.flatMap { decisionContent.sources[$0]?.title } ?? "Unknown show"
        return snapshot.orderedEntries.compactMap { item in
            guard item.state == .ready, !item.isTombstone,
                  !hiddenEntryIDs.contains(item.entryID),
                  !decisionContent.queue.contains(where: { $0.entryID == item.entryID }),
                  let title = item.title, let offer = item.mediaOffer, offer.isPrepared,
                  let revisionID = offer.revisionID else { return nil }
            let date = Date(timeIntervalSince1970: TimeInterval(item.publishedAtMilliseconds ?? 0) / 1_000)
            let duration = Self.cloudPlaybackDuration(item)
            return LibraryRow(
                id: item.entryID, title: title, showTitle: showTitle, showID: feedID,
                durationText: duration.map(LibraryClockFormat.duration), durationSeconds: duration,
                removal: .none, publishedAt: date, removalText: nil, checkpointText: nil,
                isStarted: startedEntries.contains(item.entryID) || progress[item.entryID] != nil,
                summary: "", resumeSeconds: progress[item.entryID]?.positionSeconds,
                kind: .podcastEpisode, podcastChapters: item.chapters,
                podcastChapterRevisionID: revisionID, memberIDs: [item.entryID], hasPreparedMedia: true)
        }
    }

    func cloudItemForSupplementalEntry(_ entryID: ItemID) -> CloudCatalogItem? {
        guard cloudCatalogIsCurrent, let item = cloudState.managedItem(entryID),
              item.state == .ready, !item.isTombstone,
              !cloudState.hiddenByCloudOutcome(entryID),
              !decisionContent.queue.contains(where: { $0.entryID == entryID }),
              item.mediaOffer?.isPrepared == true else { return nil }
        return item
    }

    static func cloudPlaybackDuration(_ item: CloudCatalogItem) -> TimeInterval? {
        (item.revision?.durationMilliseconds ?? item.durationMilliseconds).map { TimeInterval($0) / 1_000 }
    }

    func cloudOffer(for entryID: ItemID) -> LibraryMediaOffer? {
        cloudItemForSupplementalEntry(entryID)?.mediaOffer
    }

    func isCloudSupplementalEntry(_ entryID: ItemID) -> Bool {
        cloudItemForSupplementalEntry(entryID) != nil
    }

    /// Projects Mac rows first and then the current, owner-bound cloud feed in server order.
    func rebuildRows() {
        refreshEpisodeProjection()
        let visible = projectedEpisodeContent
        let macRows = LibraryRowBuilder.rows(
            content: visible, checkpoints: checkpoints, clock: clockFormat, started: startedEntries)
        let cloudIsCurrent = cloudCatalogIsCurrent
        let hiddenEntryIDs = cloudIsCurrent ? cloudState.hiddenCloudEntryIDs : []
        let filteredMacRows = cloudIsCurrent ? macRows.filter { !hiddenEntryIDs.contains($0.id) } : macRows
        let existingIDs = Set(filteredMacRows.map(\.id))
        let supplemental = cloudSupplementalRows(hiddenEntryIDs: hiddenEntryIDs)
            .filter { !existingIDs.contains($0.id) }
        installProjectedRows(filteredMacRows + supplemental)
        refreshProgress()
    }

    /// Recomputes `progress` from every device's records and what the player has loaded.
    func refreshProgress() {
        refreshEpisodeProjection()
        let completed = Set(projectedEpisodeContent.listening.filter { $0.value.isCompleted }.keys)
        let player = handoffState.player
        let playing = player?.item.map { (id: $0.entryID, position: player?.position ?? 0, isPlaying: player?.isPlaying ?? false) }
        let next = InProgressOrdering.progress(
            checkpoints: checkpoints, ownPositions: handoffState.ownPositions, completed: completed,
            durations: entryDurations, nowPlaying: playing, now: now().addingTimeInterval(handoffState.clockOffset))
        if next != progress { installProgressProjection(next) }
        // Playing an episode again takes it out of the played-out set; its new position decides from here.
        if let loaded = player?.item?.entryID, player?.status != .ended {
            playedOut[loaded] = nil
            forgetFinishedHere(loaded, because: "played again")
        }
        var ended = InProgressOrdering.finished(
            checkpoints: checkpoints, ownPositions: handoffState.ownPositions, completed: completed,
            durations: entryDurations, nowPlaying: playing, now: now().addingTimeInterval(handoffState.clockOffset))
        for (id, at) in playedOut where !completed.contains(id) { ended[id] = max(ended[id] ?? .distantPast, at) }
        if ended != finished { installFinishedProjection(ended) }
    }
}
