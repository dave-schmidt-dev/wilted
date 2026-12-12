import CryptoKit
import Foundation
import SwiftData
import Testing
import WiltedDomain
@testable import WiltedLibrary
@testable import WiltedProducer

@Suite("Cloud handback import")
struct CloudHandbackTests {
    @Test func missingLocalMetadataKeepsAutomaticDownloadHeldAcrossRelaunchButAllowsManualDownload() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let journal = try PreparationAuthorityJournal(
            phase: .applyingLocal, scope: fixture.cloudScope,
            transferID: "synthetic-transfer", snapshot: fixture.authority
        )
        try fixture.journalStore.save(journal, expectedGeneration: 0)
        try await fixture.store.reserveCloudPreparationImport(
            from: fixture.authority, entryID: fixture.episode.itemID, revisionID: nil
        )
        try fixture.journalStore.removeAfterConfirmedLocal(
            journal.journalID, confirmedGeneration: journal.generation + 1,
            localScope: fixture.localScope
        )

        let reopened = try LocalLibraryStore(
            url: fixture.libraryURL, preparationAuthorityEnvironment: fixture.environment
        )
        #expect(try await reopened.podcastEpisode(for: fixture.episode.itemID) == nil,
                "the Local RSS row is still missing after restart")
        #expect(try await reopened.hasUnresolvedCloudPreparationImport(for: fixture.episode.itemID))
        #expect(try await reopened.claimPodcastDownload(
            episodeID: fixture.episode.itemID, scope: .automaticNotInFlight
        ) == false, "the durable import hold survives a store reopen")
        #expect(try await reopened.unfinishedPodcastDownloads().isEmpty)

        let admission = try await reopened.admitPodcastEpisodes(
            [fixture.episode], admission: .incremental, claimingNewest: 3
        )
        #expect(admission.admission.saved == [fixture.episode.itemID])
        #expect(admission.claimed.isEmpty, "matching RSS must not start an automatic competing download")
        #expect(try await reopened.hasUnresolvedCloudPreparationImport(for: fixture.episode.itemID),
                "matching RSS does not expire the handback hold")
        #expect(try await reopened.claimPodcastDownload(
            episodeID: fixture.episode.itemID, scope: .automaticNotInFlight
        ) == false)

        #expect(try await reopened.claimPodcastDownload(
            episodeID: fixture.episode.itemID, scope: .notInFlight
        ), "the existing explicit Local Download action can claim through the cloud hold")
        #expect(try await reopened.hasUnresolvedCloudPreparationImport(for: fixture.episode.itemID),
                "manual admission does not delete or expire the durable hold")
        #expect(try await reopened.unfinishedPodcastDownloads().map(\.episodeID) == [fixture.episode.itemID])
    }

    @Test func rawLocalDownloadDoesNotReleaseDifferentRevisionCloudHold() async throws {
        let fixture = try await Fixture(saveEpisode: true)
        defer { fixture.remove() }
        let applying = try PreparationAuthorityJournal(
            phase: .applyingLocal, scope: fixture.cloudScope,
            transferID: "raw-download-hold", snapshot: fixture.authority
        )
        try fixture.journalStore.save(applying, expectedGeneration: 0)
        let heldCloudRevision = try RevisionID(rawValue: "cloud-prepared-revision")
        try await fixture.store.reserveCloudPreparationImport(
            from: fixture.authority, entryID: fixture.episode.itemID, revisionID: heldCloudRevision
        )
        try fixture.journalStore.removeAfterConfirmedLocal(
            applying.journalID, confirmedGeneration: applying.generation + 1,
            localScope: fixture.localScope
        )

        let bytes = Data("manual Local download".utf8)
        let contentHash = "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let localRevisionID = try RevisionID.derive(
            podcastDownloadedAudioItemID: fixture.episode.itemID, contentHash: contentHash
        )
        let mediaURL = fixture.root.appendingPathComponent("raw-local-download.mp3")
        try bytes.write(to: mediaURL)
        let revision = try AudioRevision(
            itemID: fixture.episode.itemID, revisionID: localRevisionID, durationSeconds: 12,
            byteCount: Int64(bytes.count), contentHash: contentHash, mediaType: "audio/mpeg",
            createdAt: Timestamp(fixture.origin), schemaVersion: 1
        )
        let download = try PodcastDownload(
            episodeID: fixture.episode.itemID, status: .completed,
            bytesReceived: Int64(bytes.count), expectedByteCount: Int64(bytes.count),
            localURL: mediaURL, contentHash: contentHash, updatedAt: Timestamp(fixture.origin)
        )
        try await fixture.store.finalizePodcastDownload(
            revision: revision, mediaURL: mediaURL, download: download
        )

        #expect(localRevisionID != heldCloudRevision)
        #expect(try await fixture.store.readyRevision(for: fixture.episode.itemID)?.revision.revisionID == localRevisionID)
        #expect(try await fixture.store.cloudPreparationImportState(for: fixture.episode.itemID) == .pending)
        #expect(try await fixture.store.hasUnresolvedCloudPreparationImport(for: fixture.episode.itemID),
                "a raw download must not erase a hold for the different cloud revision")
    }

    @Test func verifiedExactRevisionImportsOnlyAfterRSSMetadataMatches() async throws {
        let fixture = try await Fixture(saveEpisode: true)
        defer { fixture.remove() }
        let bytes = Data("verified synthetic cloud media".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let contentHash = "sha256:\(digest)"
        let revisionID = try RevisionID.derive(
            podcastDownloadedAudioItemID: fixture.episode.itemID, contentHash: contentHash
        )
        let preparedAt = Int64(fixture.origin.timeIntervalSince1970 * 1_000)
        let descriptor = try Fixture.descriptor(
            revisionID: revisionID, digest: digest, byteCount: Int64(bytes.count), preparedAt: preparedAt
        )
        let cache = fixture.root.appendingPathComponent("cloud-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let source = cache.appendingPathComponent("verified.mp3")
        try bytes.write(to: source)
        let cached = CloudCachedMedia(
            scope: fixture.cloudScope, entryID: fixture.episode.itemID,
            descriptor: descriptor, fileURL: source
        )
        let authority = try fixture.snapshot(preparedRevisionID: revisionID)
        let applying = try PreparationAuthorityJournal(
            phase: .applyingLocal, scope: fixture.cloudScope,
            transferID: "synthetic-import-transfer", snapshot: authority
        )
        try fixture.journalStore.save(applying, expectedGeneration: 0)
        try fixture.journalStore.removeAfterConfirmedLocal(
            applying.journalID, confirmedGeneration: applying.generation + 1,
            localScope: fixture.localScope
        )

        let mismatch = try fixture.makeEpisode(title: "A different local title")
        do {
            _ = try await fixture.store.importVerifiedCloudRevision(
                from: authority, localScope: fixture.localScope, episode: mismatch, cached: cached
            )
            Issue.record("a different RSS title must not adopt the cloud revision")
        } catch {
            #expect(error as? CloudPreparationImportError == .metadataMismatch)
        }
        #expect(try await fixture.store.readyRevision(for: fixture.episode.itemID) == nil)

        let chapterKey = SHA256.hash(data: Data(fixture.episode.itemID.rawValue.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let chapterDirectory = fixture.libraryURL.deletingLastPathComponent()
            .appendingPathComponent(fixture.libraryURL.lastPathComponent + ".podcast-chapters", isDirectory: true)
        let sidecar = chapterDirectory.appendingPathComponent(chapterKey + ".prepared.json")
        try FileManager.default.createDirectory(at: sidecar, withIntermediateDirectories: true)
        let firstImport = try await fixture.store.importVerifiedCloudRevision(
            from: authority, localScope: fixture.localScope, episode: fixture.episode, cached: cached
        )
        #expect(firstImport, "chapter sidecar failure does not report committed audio as failed")
        #expect(try await fixture.store.cloudPreparationImportState(for: fixture.episode.itemID) == .verified)
        #expect(try await fixture.store.hasUnresolvedCloudPreparationImport(for: fixture.episode.itemID) == false)
        #expect(await fixture.store.preparedPodcastChapters(
            for: fixture.episode.itemID, revisionID: revisionID
        ) == nil)
        try FileManager.default.removeItem(at: sidecar)

        #expect(try await fixture.store.importVerifiedCloudRevision(
            from: authority, localScope: fixture.localScope, episode: fixture.episode, cached: cached
        ), "replay repairs the chapter sidecar without replacing the committed audio")
        let stored = try #require(try await fixture.store.readyRevision(
            for: fixture.episode.itemID, revisionID: revisionID
        ))
        #expect(stored.revision.revisionID == revisionID)
        #expect(stored.revision.contentHash == contentHash)
        #expect(stored.mediaURL != source)
        #expect(try MediaHash.sha256(fileAt: stored.mediaURL) == contentHash)
        #expect(try await fixture.store.preparationOutcome(for: fixture.episode.itemID, revisionID: revisionID)?.policyDigest == "policy-fixture")
        #expect(try await fixture.store.cloudPreparationImportState(for: fixture.episode.itemID) == .verified)
        #expect(await fixture.store.preparedPodcastChapters(
            for: fixture.episode.itemID, revisionID: revisionID
        )?.chapters.count == 1)
        #expect(try await fixture.store.podcastEpisodesToPrepareAgain().isEmpty,
                "imported cloud provenance must not trigger automatic local reprocessing")
    }

    private struct Fixture {
        let root: URL
        let environment: PreparationAuthorityStoreEnvironment
        let libraryURL: URL
        let store: LocalLibraryStore
        let feed: PodcastFeed
        let episode: PodcastEpisode
        let cloudScope: PreparationAuthorityScope
        let localScope: PreparationAuthorityScope
        let authority: PreparationAuthoritySnapshot
        let journalStore: PreparationAuthorityJournalStore
        let origin = Date(timeIntervalSince1970: 1_700_000_000)

        init(saveEpisode: Bool = false) async throws {
            let testRoot = OwnedTestTemp.root.appendingPathComponent(
                "wilted-authority-test-cloud-handback-\(UUID().uuidString.lowercased())"
            )
            let testEnvironment = try PreparationAuthorityStoreEnvironment
                .createIsolatedSyntheticDirectory(at: testRoot)
            let testLibraryURL = testRoot.appendingPathComponent("library.sqlite")
            let testStore = try LocalLibraryStore(
                url: testLibraryURL, preparationAuthorityEnvironment: testEnvironment
            )
            let feedURL = URL(string: "https://feeds.example.org/cloud-handback/feed.xml")!
            let feedID = try ItemID.derivePodcastFeed(from: feedURL)
            let testOrigin = Date(timeIntervalSince1970: 1_700_000_000)
            let testFeed = try PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Synthetic feed",
                                           author: nil, artworkURL: nil, createdAt: Timestamp(testOrigin))
            let enclosure = URL(string: "https://media.example.org/cloud-handback/episode.mp3")!
            let testEpisode = try PodcastEpisode(
                itemID: ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "cloud-handback", enclosureURL: enclosure),
                feedID: feedID, feedURL: feedURL, rssGUID: "cloud-handback", title: "Synthetic handback episode",
                publishedTime: Timestamp(testOrigin), enclosureURL: enclosure, enclosureMediaType: "audio/mpeg",
                enclosureByteCount: 1_024, durationSeconds: 12, createdAt: Timestamp(testOrigin)
            )
            try await testStore.save(feed: testFeed)
            try await testStore.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: Timestamp(testOrigin)))
            if saveEpisode { try await testStore.save(episode: testEpisode) }
            let testCloudScope = try PreparationAuthorityScope(
                ownerID: "owner-test", projectID: "project-test", producerID: "mac-test",
                feedID: feedID.rawValue, epoch: 1
            )
            let testLocalScope = try testCloudScope.advancingEpoch()
            let testAuthority = try Self.makeSnapshot(
                scope: testCloudScope, episode: testEpisode, preparedRevisionID: nil
            )
            let testJournalStore = try PreparationAuthorityJournalStore(
                libraryURL: testLibraryURL, feedID: feedID.rawValue, environment: testEnvironment
            )
            root = testRoot
            environment = testEnvironment
            libraryURL = testLibraryURL
            store = testStore
            feed = testFeed
            episode = testEpisode
            cloudScope = testCloudScope
            localScope = testLocalScope
            authority = testAuthority
            journalStore = testJournalStore
        }

        func makeEpisode(title: String) throws -> PodcastEpisode {
            let feedURL = feed.canonicalURL
            let enclosure = URL(string: "https://media.example.org/cloud-handback/episode.mp3")!
            return try PodcastEpisode(
                itemID: ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: "cloud-handback", enclosureURL: enclosure),
                feedID: feed.itemID, feedURL: feedURL, rssGUID: "cloud-handback", title: title,
                publishedTime: Timestamp(origin), enclosureURL: enclosure, enclosureMediaType: "audio/mpeg",
                enclosureByteCount: 1_024, durationSeconds: 12, createdAt: Timestamp(origin)
            )
        }

        func snapshot(preparedRevisionID: RevisionID?) throws -> PreparationAuthoritySnapshot {
            try Self.makeSnapshot(scope: cloudScope, episode: episode, preparedRevisionID: preparedRevisionID)
        }

        static func makeSnapshot(
            scope: PreparationAuthorityScope, episode: PodcastEpisode, preparedRevisionID: RevisionID?
        ) throws -> PreparationAuthoritySnapshot {
            let episodeRecord = try PreparationAuthorityEpisode(
                episodeID: episode.itemID.rawValue,
                fingerprint: MediaHash.sha256(text: PodcastEpisodeIdentityMatcher.normalizedTitle(episode.title)),
                publishedAtMilliseconds: 1_700_000_000_000, durationMilliseconds: 12_000,
                byteCount: 1_024, eligibility: .eligible, decision: .keep,
                duplicateState: .none, duplicateMembers: [],
                preparedRevisionID: preparedRevisionID?.rawValue
            )
            let policy = try PreparationAuthorityPolicy(
                autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
                removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
            )
            let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
            return try PreparationAuthoritySnapshot(
                scope: scope,
                records: [.episode(episodeRecord), .cursor(cursor), .policy(policy)]
            )
        }

        static func descriptor(
            revisionID: RevisionID, digest: String, byteCount: Int64, preparedAt: Int64
        ) throws -> CloudRevisionDescriptor {
            let payload: [String: Any] = [
                "revisionID": revisionID.rawValue,
                "manifestSHA256": String(repeating: "b", count: 64),
                "sha256": digest,
                "byteCount": byteCount,
                "mediaType": "audio/mpeg",
                "durationMilliseconds": 12_000,
                "generation": 1,
                "etag": "\"sha256-\(digest)-1\"",
                "intentID": "auto:\(String(repeating: "1", count: 64))",
                "policyDigest": "policy-fixture",
                "preparedAtMilliseconds": preparedAt,
                "chapters": [["title": "Opening", "startSeconds": 0.0]],
                "provenance": [
                    "runtime": [
                        "engineVersion": "pipeline-fixture", "architecture": "x86_64",
                        "pythonVersion": "3.12", "sherpaOnnxVersion": "1.0",
                        "numpyVersion": "2.0", "ffmpegVersion": "7.0",
                        "modelID": "fixture-model", "modelRevision": "fixture-revision",
                        "modelSHA256": [:], "promptVersion": "fixture-prompt"
                    ],
                    "runtimeFingerprint": "sha256:\(String(repeating: "c", count: 64))",
                    "policyVersion": "fixture-policy", "labelProvider": "stub", "labelModel": "stub"
                ]
            ]
            return try JSONDecoder().decode(
                CloudRevisionDescriptor.self, from: JSONSerialization.data(withJSONObject: payload)
            )
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
