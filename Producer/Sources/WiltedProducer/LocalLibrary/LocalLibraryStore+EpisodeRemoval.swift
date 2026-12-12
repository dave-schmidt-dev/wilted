import CryptoKit
import Foundation
import SwiftData
import WiltedDomain

extension LocalLibraryStore {
    /// One episode the listener removed, and when.
    public struct PodcastEpisodeDismissal: Equatable, Sendable {
        public let episodeID: ItemID
        public let feedID: ItemID?
        public let title: String?
        public let dismissedAt: Timestamp
    }

    /// Marks one episode dismissed and reclaims its per-revision artifacts.
    ///
    /// The row itself survives, carrying `removalKind = .dismissed` --
    /// `restoreEpisode` is what reverses this, the same store operation that
    /// reverses `retireEpisode`. Deleting the row used to be the other half
    /// of dismissal, paired with a tombstone in a standalone table so the
    /// next refresh would not silently re-admit what was just removed; the
    /// state column makes that unnecessary, because a row a refresh already
    /// sees as "existing" is left alone regardless of its removal state.
    ///
    /// The queue, download, speed, artwork, revision, and transcript records
    /// still go -- dismissal keeps reclaiming those artifacts, only the state
    /// representation changed. The preparation journal stays, so the Removed
    /// list can still say a preparation happened for this episode, and
    /// restoring should not resurrect a finished cut with no revision or
    /// transcript behind it.
    ///
    /// The records name media, and records equal audio: once the deletions
    /// commit, the files they named are deleted directly. A `RevisionID` is
    /// derived from content, so two episodes with identical bytes share one
    /// audio revision and one file; the deletion primitive keeps any file a
    /// surviving revision, download, or artwork record still names, so an
    /// episode that survives this call keeps its audio.
    ///
    /// Idempotent against a second dismissal, which keeps the first
    /// dismissal's timestamp and returns false. Dismissing an episode that
    /// is currently retired is allowed and overwrites the retirement --
    /// dismissal was always the stronger of the two removals.
    @discardableResult
    public func dismissPodcastEpisode(_ episodeID: ItemID, at dismissedAt: Timestamp = Timestamp(Date())) throws -> Bool {
        try requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        let context = ModelContext(container)
        let identifier = episodeID.rawValue
        let existing = try context.fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>())
            .first(where: { $0.id == identifier })
        guard let episode = existing else {
            // No row for this id at all -- a legacy or never-admitted episode.
            // Dismissal must still stick, the same way it did when a separate
            // tombstone table could record a removal with no matching row.
            // With no row there are no records to read media from, so nothing
            // is deleted here.
            context.insert(LocalLibrarySchemaV13Models.PodcastEpisodeRecord(
                placeholderForDismissalID: identifier, feedID: nil, title: nil, dismissedAt: dismissedAt.date
            ))
            try stagePlaylistEntryRemoval(entryIDs: [identifier], in: context)
            try context.save()
            return true
        }
        guard episode.removalKind != PodcastEpisodeRemovalKind.dismissed.rawValue else { return false }
        let doomedMedia = try Self.deleteMediaRecords(forEpisodesWithIDs: [identifier], in: context)
        episode.removalKind = PodcastEpisodeRemovalKind.dismissed.rawValue
        episode.retiredAt = dismissedAt.date
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastQueueRecord>())
        where record.episodeID == identifier { context.delete(record) }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastPlaybackSpeedRecord>())
        where record.itemID == identifier { context.delete(record) }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV7Models.TranscriptRecord>())
        where record.itemID == identifier {
            context.delete(record)
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV21Models.PlaybackRecord>())
        where record.itemID == identifier {
            context.delete(record)
        }
        try stagePlaylistEntryRemoval(entryIDs: [identifier], in: context)
        try context.save()
        deleteMediaIfUnreferenced(doomedMedia)
        return true
    }

    /// Every episode currently dismissed, newest removal first.
    public func dismissedPodcastEpisodes() throws -> [PodcastEpisodeDismissal] {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>())
            .filter { $0.removalKind == PodcastEpisodeRemovalKind.dismissed.rawValue }
            .sorted { ($0.retiredAt ?? $0.createdAt) > ($1.retiredAt ?? $1.createdAt) }
            .compactMap { record in
                guard let episodeID = try? ItemID(rawValue: record.id) else { return nil }
                return PodcastEpisodeDismissal(
                    episodeID: episodeID,
                    feedID: try? ItemID(rawValue: record.feedID),
                    title: record.title,
                    dismissedAt: Timestamp(record.retiredAt ?? record.createdAt)
                )
            }
    }

    /// Removes a subscription and every record Wilted stored on its behalf.
    ///
    /// Records and the media they named. The revision, download, and artwork
    /// records of every episode of the feed are read before they are deleted,
    /// and once the single save commits their files are deleted directly --
    /// subject to the same shared-file guard dismissal uses, so a file another
    /// surviving record still names stays. There is no undo: resubscribing
    /// admits the feed again from scratch.
    ///
    /// Every deletion is staged in one `ModelContext` and committed by one
    /// save, so the cascade commits whole or not at all. A feed with nothing
    /// left to delete writes nothing, so a duplicate confirm coalesces and
    /// returns 0.
    ///
    /// - Throws: `LocalLibraryRemovalError` naming the stage reached; no
    ///   record changed.
    @discardableResult
    public func unsubscribeFromPodcast(feedID: ItemID) throws -> Int {
        try requirePodcastFeedLocalAdmission(feedID: feedID)
        return try Self.performRemoval(.unsubscribe, startingAt: .subscription) { stage in
            let context = ModelContext(container)
            context.autosaveEnabled = false
            defer { if context.hasChanges { context.rollback() } }
            let feed = feedID.rawValue
            var staged = 0
            func remove(_ record: some PersistentModel) { context.delete(record); staged += 1 }

            for record in try context.fetch(FetchDescriptor<LocalLibraryCurrentSubscriptionRecord>())
            where record.feedID == feed { remove(record) }
            try Self.reachRemovalStage(.subscription)

            stage = .feed
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.PodcastFeedRecord>())
            where record.id == feed { remove(record) }
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.PodcastFeedPolicyRecord>())
            where record.feedID == feed { remove(record) }
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV16Models.EpisodeMatchRuleRecord>())
            where record.feedID == feed { remove(record) }
            // Resubscription creates new source generations. Association proof
            // belongs to the removed feed generation and cannot bind those rows.
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV20Models.EpisodeAssociationRecord>())
            where record.feedID == feed { remove(record) }
            try Self.reachRemovalStage(.feed)

            stage = .episodes
            let episodes = try context.fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>())
                .filter { $0.feedID == feed }
            let episodeIDs = Set(episodes.map(\.id))
            let doomedMedia = try mediaURLs(forEpisodesWithIDs: episodeIDs, feedID: feed, in: context)
            for record in episodes { remove(record) }
            staged += try stageEpisodeLinkRemoval(for: episodeIDs, in: context)
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV16Models.EpisodeDecisionRecord>())
            where episodeIDs.contains(record.episodeID) { remove(record) }
            staged += try stagePlaylistEntryRemoval(entryIDs: episodeIDs, in: context)
            try Self.reachRemovalStage(.episodes)

            stage = .queue
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastQueueRecord>())
            where episodeIDs.contains(record.episodeID) { remove(record) }
            try Self.reachRemovalStage(.queue)

            stage = .downloads
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
            where episodeIDs.contains(record.episodeID) { remove(record) }
            try Self.reachRemovalStage(.downloads)

            stage = .playbackSpeeds
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastPlaybackSpeedRecord>())
            where episodeIDs.contains(record.itemID) { remove(record) }
            try Self.reachRemovalStage(.playbackSpeeds)

            // Artwork is owned by the feed as well as by its episodes.
            stage = .artwork
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastArtworkRecord>())
            where episodeIDs.contains(record.ownerID) || record.ownerID == feed { remove(record) }
            try Self.reachRemovalStage(.artwork)

            stage = .revisions
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
            where episodeIDs.contains(record.itemID) {
                remove(record)
            }
            try Self.reachRemovalStage(.revisions)

            stage = .transcripts
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV7Models.TranscriptRecord>())
            where episodeIDs.contains(record.itemID) {
                remove(record)
            }
            try Self.reachRemovalStage(.transcripts)

            stage = .playback
            for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV21Models.PlaybackRecord>())
            where episodeIDs.contains(record.itemID) {
                remove(record)
            }
            try Self.reachRemovalStage(.playback)

            // A dismissal is now a state on the episode row itself, deleted with
            // it above, so resubscribing starts clean rather than inheriting a
            // blocklist the listener can no longer see anywhere -- no separate
            // tombstone table to sweep here any more.
            guard staged > 0 else { return 0 }
            stage = .save
            try Self.reachRemovalStage(.save)
            try context.save()
            deleteMediaIfUnreferenced(doomedMedia)
            return episodeIDs.count
        }
    }

    /// The media files the given episodes' revision, download, and artwork
    /// records and the feed's artwork records name: the set `deleteMediaRecords`
    /// collects, read without deleting because unsubscribe deletes those
    /// records in separate stages.
    private func mediaURLs(
        forEpisodesWithIDs episodeIDs: Set<String>,
        feedID: String? = nil,
        in context: ModelContext
    ) throws -> [URL] {
        var urls: [URL] = []
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
        where episodeIDs.contains(record.itemID) {
            if let value = record.mediaURL, let mediaURL = URL(string: value) { urls.append(mediaURL) }
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
        where episodeIDs.contains(record.episodeID) {
            if let value = record.localURL, let mediaURL = URL(string: value) { urls.append(mediaURL) }
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastArtworkRecord>())
        where episodeIDs.contains(record.ownerID) || (feedID != nil && record.ownerID == feedID) {
            if let value = record.localURL, let mediaURL = URL(string: value) { urls.append(mediaURL) }
        }
        return urls
    }

    /// A refresh keeps the creation date that identifies this episode in completion receipts.
    /// A dismissal placeholder has no source episode yet, even if its feed is already known.
    static func apply(
        _ episode: PodcastEpisode,
        to record: LocalLibrarySchemaV13Models.PodcastEpisodeRecord
    ) throws {
        let isDismissalPlaceholder = record.feedURL == LocalLibrarySchemaV13Models.dismissalPlaceholderURL
            && record.enclosureURL == record.feedURL
        let preservesGeneration = !isDismissalPlaceholder
            && record.id == episode.itemID.rawValue
            && record.feedID == episode.feedID.rawValue
        record.feedID = episode.feedID.rawValue
        record.feedURL = episode.feedURL.absoluteString
        record.rssGUID = episode.rssGUID
        record.title = episode.title
        record.author = episode.author
        record.publishedTime = episode.publishedTime?.date
        record.enclosureURL = episode.enclosureURL.absoluteString
        record.enclosureMediaType = episode.enclosureMediaType
        record.enclosureByteCount = episode.enclosureByteCount
        record.durationSeconds = episode.durationSeconds
        record.artworkURL = episode.artworkURL?.absoluteString
        record.transcriptSources = try LocalLibrarySchemaV13Models.PodcastEpisodeRecord.encode(episode.transcriptSources)
        record.notes = episode.notes
        if !preservesGeneration {
            record.createdAt = episode.createdAt.date
        }
    }

}
