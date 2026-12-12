import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

extension LocalLibraryStoreTests {
    func testEveryDirectLocalAdmissionIsFeedFencedWithoutBlockingOtherFeedsOrArticles() async throws {
        let root = OwnedTestTemp.root
            .appendingPathComponent("wilted-authority-test-store-fence-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("library.sqlite")
        let store = try LocalLibraryStore(url: libraryURL,
                                          preparationAuthorityEnvironment: environment)
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let (feedA, episodesA) = try episodes(
            feedURL: URL(string: "https://podcasts.example.test/authority-a/feed.xml")!, origin: origin, daysAgo: [1]
        )
        let (feedB, episodesB) = try episodes(
            feedURL: URL(string: "https://podcasts.example.test/authority-b/feed.xml")!, origin: origin, daysAgo: [1]
        )
        try await store.save(feed: feedA)
        try await store.save(feed: feedB)
        try await store.save(subscription: PodcastSubscription(feedID: feedA.itemID, subscribedAt: Timestamp(origin)))
        try await store.save(subscription: PodcastSubscription(feedID: feedB.itemID, subscribedAt: Timestamp(origin)))
        try await store.savePodcastEpisodes(episodesA, admission: .backfill)
        try await store.savePodcastEpisodes(episodesB, admission: .backfill)

        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "project-test",
                                                  producerID: "mac-test", feedID: feedA.itemID.rawValue, epoch: 0)
        let episode = try PreparationAuthorityEpisode(
            episodeID: episodesA[0].itemID.rawValue,
            fingerprint: "sha256:" + String(repeating: "0", count: 64),
            publishedAtMilliseconds: nil, durationMilliseconds: nil, byteCount: nil,
            eligibility: .eligible, decision: .undecided, duplicateState: .none, duplicateMembers: []
        )
        let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
        let policy = try PreparationAuthorityPolicy(autoKeep: false, autoDownload: false, autoPrepare: false,
                                                     keptLimit: nil, removeAds: true, timezone: "UTC",
                                                     offPeakStartMinute: nil, offPeakEndMinute: nil)
        let snapshot = try PreparationAuthoritySnapshot(scope: scope, records: [
            .episode(episode), .cursor(cursor), .policy(policy)
        ])
        let journalStore = try PreparationAuthorityJournalStore(libraryURL: libraryURL, feedID: feedA.itemID.rawValue,
                                                                 environment: environment)
        let pending = try PreparationAuthorityJournal(phase: .drainingLocal, scope: scope,
                                                       transferID: "transfer-fence", snapshot: snapshot)
        try journalStore.save(pending, expectedGeneration: 0)

        do { _ = try await store.savePodcastEpisodes(episodesA, admission: .incremental); XCTFail("feed refresh passed a pending authority fence") }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        do { _ = try await store.claimPodcastDownload(episodeID: episodesA[0].itemID); XCTFail("download claim passed a pending authority fence") }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        let choice = EpisodeDecisionRecord(episodeID: episodesA[0].itemID, decision: .keep,
                                           source: .manual, decidedAt: Timestamp(origin))
        do { _ = try await store.admitEpisode(choice); XCTFail("frozen feed decision was committed") }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        do { _ = try await store.issueWorkTicket(kind: .podcastDownload, subjectID: episodesA[0].itemID.rawValue,
                                                  requestedAt: Timestamp(origin)); XCTFail("frozen feed ticket was committed") }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        do {
            _ = try await store.retireEpisodes([episodesB[0].itemID, episodesA[0].itemID])
            XCTFail("mixed-feed episode batch crossed a pending authority fence")
        }
        catch { XCTAssertEqual(error as? PreparationAuthorityError, .localWorkFrozen) }
        let freeFeedRemoval = try await store.removalKind(for: episodesB[0].itemID)
        XCTAssertNil(freeFeedRemoval, "the free-feed row was not partially retired before the mixed batch failed")

        // The unrelated feed and article ticket still use the Local path.
        _ = try await store.savePodcastEpisodes(episodesB, admission: .incremental)
        let localClaim = try await store.claimPodcastDownload(episodeID: episodesB[0].itemID)
        XCTAssertTrue(localClaim)
        let articleTicket = try await store.issueWorkTicket(kind: .articlePreparation, subjectID: "article-local",
                                                            requestedAt: Timestamp(origin))
        XCTAssertEqual(articleTicket.kind, .articlePreparation)
        let heldEpisodes = try await store.podcastEpisodes(for: feedA.itemID)
        XCTAssertEqual(heldEpisodes.count, 1)
    }
}
