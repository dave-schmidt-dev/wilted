import Foundation
import XCTest
import WiltedDomain
@testable import WiltedProducer

extension LocalLibraryStoreTests {
    private func seededCacheStore(
        _ name: String = #function, guids: [String] = ["a", "b", "c"]
    ) async throws -> (store: LocalLibraryStore, url: URL, ids: [ItemID]) {
        let url = makeURL(name)
        let feedURL = URL(string: "https://podcasts.example.test/cache.xml")!
        let (feed, values) = try episodes(feedURL: feedURL, origin: Date(timeIntervalSince1970: 1_700_000_000),
                                          daysAgo: Array(1...guids.count))
        let store = try LocalLibraryStore(url: url)
        try await store.save(feed: feed)
        for value in values { try await store.save(episode: value) }
        return (store, url, values.map(\.itemID))
    }

    /// The parts of a snapshot a sync round publishes, compared by value.
    private func assertSnapshotCacheMatchesFreshDecode(
        _ store: LocalLibraryStore, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let cached = try await store.cachedPublicationSnapshot()
        let fresh = try await store.podcastLibrarySnapshot(profile: .publication)
        XCTAssertEqual(cached.episodes, fresh.episodes, file: file, line: line)
        XCTAssertEqual(cached.podcastQueue.episodeIDs, fresh.podcastQueue.episodeIDs, file: file, line: line)
        XCTAssertEqual(cached.podcastQueue.currentEpisodeID, fresh.podcastQueue.currentEpisodeID, file: file, line: line)
        XCTAssertEqual(cached.retiredAtByEpisode, fresh.retiredAtByEpisode, file: file, line: line)
        XCTAssertEqual(cached.removalKindByEpisode, fresh.removalKindByEpisode, file: file, line: line)
        XCTAssertEqual(cached.listeningStates, fresh.listeningStates, file: file, line: line)
        XCTAssertEqual(Set(cached.readyRevisions.keys), Set(fresh.readyRevisions.keys), file: file, line: line)
        XCTAssertEqual(cached.preparedPodcastChapters, fresh.preparedPodcastChapters, file: file, line: line)
    }

    func testSnapshotCacheUnchangedSecondReadDecodesNothing() async throws {
        let (store, url, _) = try await seededCacheStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let first = try await store.cachedPublicationSnapshot()
        let firstIdentity = try await store.cachedPublicationIdentitySnapshot()
        let decodes = await store.cachedPublicationDecodeCount
        let fetches = await store.podcastLibrarySnapshotFetchCount
        XCTAssertEqual(decodes, 1, "the identity read reuses the snapshot the first read decoded")

        let second = try await store.cachedPublicationSnapshot()
        let secondIdentity = try await store.cachedPublicationIdentitySnapshot()
        let decodesAfter = await store.cachedPublicationDecodeCount
        let fetchesAfter = await store.podcastLibrarySnapshotFetchCount
        XCTAssertEqual(decodesAfter, decodes)
        XCTAssertEqual(fetchesAfter, fetches, "an unchanged store runs no snapshot fetch")
        XCTAssertEqual(second.episodes, first.episodes)
        XCTAssertEqual(secondIdentity.associations, firstIdentity.associations)
    }

    func testSnapshotCacheReadAfterSaveEqualsFreshDecode() async throws {
        let (store, url, ids) = try await seededCacheStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = try await store.cachedPublicationSnapshot()
        let before = store.changeGeneration

        try await store.replacePodcastQueue(try PodcastQueueState(episodeIDs: [ids[1], ids[0]], currentEpisodeID: ids[1]))
        XCTAssertGreaterThan(store.changeGeneration, before, "a committed save advances the generation")
        try await assertSnapshotCacheMatchesFreshDecode(store)
        let queued = try await store.cachedPublicationSnapshot()
        XCTAssertEqual(queued.podcastQueue.episodeIDs, [ids[1], ids[0]])

        _ = try await store.retireEpisode(ids[2])
        try await assertSnapshotCacheMatchesFreshDecode(store)
        let retired = try await store.cachedPublicationSnapshot()
        XCTAssertEqual(retired.removalKindByEpisode[ids[2]], .retired)
        let identity = try await store.cachedPublicationIdentitySnapshot()
        XCTAssertEqual(identity.library.removalKindByEpisode[ids[2]], .retired)
    }

    func testSnapshotCacheReadAfterChapterWriteAndRemovalEqualsFreshDecode() async throws {
        let (store, url, ids) = try await seededCacheStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let source = try PodcastChapterSource(
            url: URL(string: "https://feeds.example.test/chapters.json")!, mediaType: PodcastChapterSource.jsonMediaType)
        let withoutChapters = try await store.cachedPublicationSnapshot()
        XCTAssertNil(withoutChapters.episodes.first { $0.itemID == ids[0] }?.chapterSource)

        let before = store.changeGeneration
        try await store.savePodcastChapterSource(source, for: ids[0])
        XCTAssertGreaterThan(store.changeGeneration, before, "a chapter file write advances the generation")
        try await assertSnapshotCacheMatchesFreshDecode(store)
        let written = try await store.cachedPublicationSnapshot()
        XCTAssertEqual(written.episodes.first { $0.itemID == ids[0] }?.chapterSource, source)

        let beforeRemoval = store.changeGeneration
        try await store.savePodcastChapterSource(nil, for: ids[0])
        XCTAssertGreaterThan(store.changeGeneration, beforeRemoval, "a chapter file removal advances the generation")
        try await assertSnapshotCacheMatchesFreshDecode(store)
        let removed = try await store.cachedPublicationSnapshot()
        XCTAssertNil(removed.episodes.first { $0.itemID == ids[0] }?.chapterSource)
    }

    func testSnapshotCacheIgnoresSavesToAnotherStore() async throws {
        let (store, url, _) = try await seededCacheStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (other, otherURL, otherIDs) = try await seededCacheStore("\(#function)-other")
        defer { try? FileManager.default.removeItem(at: otherURL.deletingLastPathComponent()) }
        _ = try await store.cachedPublicationSnapshot()
        let generation = store.changeGeneration
        let decodes = await store.cachedPublicationDecodeCount

        try await other.replacePodcastQueue(try PodcastQueueState(episodeIDs: [otherIDs[0]], currentEpisodeID: nil))
        XCTAssertEqual(store.changeGeneration, generation, "another database file's save is not a change here")
        _ = try await store.cachedPublicationSnapshot()
        let decodesAfter = await store.cachedPublicationDecodeCount
        XCTAssertEqual(decodesAfter, decodes)
    }
}
