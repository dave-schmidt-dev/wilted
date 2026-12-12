import Foundation
import SwiftData
import WiltedDomain
import WiltedLibrary

extension LocalLibraryStore {
    func requirePodcastStoreLocalAdmissionIfProduction() throws -> Bool {
        try PreparationAuthorityJournalStore(libraryURL: url, feedID: "store-bootstrap",
                                             environment: preparationAuthorityEnvironment)
            .requireLocalAdmissionIfProductionStore()
    }

    /// Creates the journal adapter bound to this store and its configured
    /// environment; callers cannot substitute a different store root.
    public func preparationAuthorityJournalStore(for feedID: ItemID) throws -> PreparationAuthorityJournalStore {
        try PreparationAuthorityJournalStore(libraryURL: url, feedID: feedID.rawValue,
                                             environment: preparationAuthorityEnvironment)
    }

    func requireLocalAuthority(for kind: WorkTicketKind, subjectID: String) throws {
        guard kind != .articlePreparation else { return }
        guard let episodeID = try? ItemID(rawValue: subjectID) else {
            throw LocalLibraryStoreError.invalidPodcastState("Invalid podcast work identity")
        }
        try requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
    }

    /// Fails closed when this feed has an unresolved ownership journal.
    /// Production Local has no sidecar and this check is constant-time.
    public func requirePodcastFeedLocalAdmission(feedID: ItemID) throws {
        try PreparationAuthorityJournalStore(libraryURL: url, feedID: feedID.rawValue,
                                             environment: preparationAuthorityEnvironment)
            .requireLocalAdmission()
    }

    /// Resolves an episode's feed without materializing its history or touching
    /// other feeds, then checks that feed's local authority journal.
    public func requirePodcastEpisodeLocalAdmission(episodeID: ItemID) throws {
        try requirePodcastEpisodesLocalAdmission([episodeID])
    }

    /// Resolves a batch in one indexed fetch before checking each affected
    /// feed. Missing rows are checked against the synthetic transfer baseline
    /// so a stale callback cannot recreate a cloud-owned episode.
    func requirePodcastEpisodesLocalAdmission<S: Sequence>(_ episodeIDs: S) throws where S.Element == ItemID {
        let requested = Set(episodeIDs.map(\.rawValue))
        guard !requested.isEmpty else { return }
        if try requirePodcastStoreLocalAdmissionIfProduction() { return }
        let context = ModelContext(container)
        let descriptor = FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>(
            predicate: #Predicate { requested.contains($0.id) }
        )
        let records = try context.fetch(descriptor)
        let foundIDs = Set(records.map(\.id))
        var feedIDs = Set<ItemID>()
        for record in records {
            guard let feedID = try? ItemID(rawValue: record.feedID) else {
                throw LocalLibraryStoreError.invalidPodcastState("Invalid podcast feed identity")
            }
            feedIDs.insert(feedID)
        }
        try requirePodcastFeedsLocalAdmission(feedIDs)
        let missingIDs = requested.subtracting(foundIDs)
        guard !missingIDs.isEmpty else { return }
        try PreparationAuthorityJournalStore(libraryURL: url, feedID: "episode-probe",
                                             environment: preparationAuthorityEnvironment)
            .requireLocalAdmission(episodeIDs: missingIDs)
    }

    /// A Local podcast mutation checks every affected feed before staging any
    /// SwiftData changes, so a mixed batch cannot partially cross the fence.
    func requirePodcastFeedsLocalAdmission<S: Sequence>(_ feedIDs: S) throws where S.Element == ItemID {
        let feeds = Set(feedIDs)
        guard !feeds.isEmpty else { return }
        if try requirePodcastStoreLocalAdmissionIfProduction() { return }
        for feedID in feeds { try requirePodcastFeedLocalAdmission(feedID: feedID) }
    }
}
