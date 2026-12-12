#if canImport(WiltedProducer)
import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer

extension WiltedMacModel {
    /// Checks a podcast's durable local ownership before a feed request starts.
    /// Known article feeds and unrelated Local content remain independent.
    func requirePodcastLocalAuthorityBeforeLoad(_ url: URL, store: LocalLibraryStore) async throws {
        let articleID = try ItemID.articleFeed(canonicalFeedURL: url)
        if try await store.articleFeed(for: articleID) != nil { return }
        let podcastID = try ItemID.derivePodcastFeed(from: url)
        try await store.requirePodcastFeedLocalAdmission(feedID: podcastID)
    }
}
#endif
