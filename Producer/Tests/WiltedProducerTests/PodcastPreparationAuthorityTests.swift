import Foundation
import Testing
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

@Suite("Podcast preparation authority")
struct PodcastPreparationAuthorityTests {
    @Test func frozenFeedRejectsDirectStartsAndEveryFinalRevisionWrite() async throws {
        let root = OwnedTestTemp.root
            .appendingPathComponent("wilted-authority-test-pipeline-\(UUID().uuidString.lowercased())")
        let environment = try PreparationAuthorityStoreEnvironment.createIsolatedSyntheticDirectory(at: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let created = Timestamp(now)
        let feedURL = URL(string: "https://feeds.example.org/authority/pipeline.xml")!
        let enclosureURL = URL(string: "https://media.example.org/authority/one.mp3")!
        let chapterSource = try PodcastChapterSource(
            url: URL(string: "https://chapters.example.org/one.json")!,
            mediaType: PodcastChapterSource.jsonMediaType
        )
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "one", enclosureURL: enclosureURL
        )
        let episode = try PodcastEpisode(
            itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: "one",
            title: "Authority test episode", enclosureURL: enclosureURL, enclosureMediaType: "audio/mpeg",
            enclosureByteCount: 14, durationSeconds: 60, chapterSource: chapterSource, createdAt: created
        )
        let store = try LocalLibraryStore(
            url: root.appendingPathComponent("library.sqlite"),
            preparationAuthorityEnvironment: environment
        )
        try await store.save(feed: PodcastFeed(itemID: feedID, canonicalURL: feedURL,
                                               title: "Authority test", createdAt: created))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        try await store.save(episode: episode)

        let originalBytes = Data("original-audio".utf8)
        let audioDirectory = root.appendingPathComponent("PodcastAudio", isDirectory: true)
            .appendingPathComponent(episodeID.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: audioDirectory, withIntermediateDirectories: true)
        let originalURL = audioDirectory.appendingPathComponent("original.mp3")
        try originalBytes.write(to: originalURL)
        let originalHash = try MediaHash.sha256(fileAt: originalURL)
        let originalRevisionID = try RevisionID.derive(downloadedAudioContentHash: originalHash)
        let originalRevision = try AudioRevision(
            itemID: episodeID, revisionID: originalRevisionID, durationSeconds: 60,
            byteCount: Int64(originalBytes.count), contentHash: originalHash, mediaType: "audio/mpeg",
            createdAt: created, schemaVersion: 3
        )
        let originalDownload = try PodcastDownload(
            episodeID: episodeID, status: .completed, bytesReceived: Int64(originalBytes.count),
            expectedByteCount: Int64(originalBytes.count), localURL: originalURL, contentHash: originalHash,
            updatedAt: created
        )
        try await store.finalizePodcastDownload(
            revision: originalRevision, mediaURL: originalURL, download: originalDownload, requireEpisode: true
        )
        let originalTranscript = try Transcript(
            itemID: episodeID, revisionID: originalRevisionID, availability: .available,
            text: "Original transcript", updatedAt: created
        )
        try await store.save(transcript: originalTranscript)
        let originalChapter = PodcastChapterMark(title: "Original chapter", startSeconds: 0)
        try await store.savePreparedPodcastChapters(
            [originalChapter], for: episodeID, revisionID: originalRevisionID
        )

        let requestID = PodcastPreparationPipeline.requestID(for: episodeID)
        let priorStatus = try PreparationStatus(
            stage: .extracting, detail: "prior attempt", cancellable: true, emittedAt: created
        )
        let priorEntry = PreparationJournalEntry(
            id: requestID + "|prior", itemID: episodeID, requestID: requestID, status: priorStatus
        )
        try await store.record(preparation: priorEntry)

        let scope = try PreparationAuthorityScope(ownerID: "owner-test", projectID: "wilted-test",
                                                  producerID: "producer-test", feedID: feedID.rawValue, epoch: 0)
        let row = try PreparationAuthorityEpisode(
            episodeID: episodeID.rawValue, fingerprint: MediaHash.sha256(text: "anonymous fingerprint"),
            publishedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000), durationMilliseconds: 60_000,
            byteCount: Int64(originalBytes.count), eligibility: .eligible, decision: .undecided,
            duplicateState: .none, duplicateMembers: []
        )
        let policy = try PreparationAuthorityPolicy(
            autoKeep: false, autoDownload: false, autoPrepare: false, keptLimit: nil,
            removeAds: true, timezone: "UTC", offPeakStartMinute: nil, offPeakEndMinute: nil
        )
        let cursor = try PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
        let snapshot = try PreparationAuthoritySnapshot(scope: scope,
                                                        records: [.episode(row), .policy(policy), .cursor(cursor)])
        let journal = try await store.preparationAuthorityJournalStore(for: feedID)
        let frozen = try PreparationAuthorityJournal(
            phase: .drainingLocal, scope: scope, transferID: "frozen-pipeline-test", snapshot: snapshot
        )
        try journal.save(frozen, expectedGeneration: 0)

        let worker = AuthorityWorkerStartProbe()
        let pipeline = PodcastPreparationPipeline(
            store: store, workDirectory: root.appendingPathComponent("Work", isDirectory: true), runner: worker,
            now: { now }
        )
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            _ = try await pipeline.prepare(episodeID: episodeID)
        }
        let latestReady = try #require(try await store.readyRevision(for: episodeID))
        let candidate = PodcastPrepareAgainCandidate(
            episodeID: episodeID, readyRevision: latestReady, isCut: false,
            keptTimeline: nil, sourceHash: nil, enclosureURL: enclosureURL
        )
        let staging = AuthorityStageStartProbe()
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            _ = try await pipeline.prepareAgain(candidate: candidate, stage: {
                await staging.markStarted()
                throw CancellationError()
            })
        }
        #expect(await worker.startCount() == 0)
        #expect(await staging.startCount() == 0)

        let successorBytes = Data("successor-audio".utf8)
        let successorURL = audioDirectory.appendingPathComponent("successor.mp3")
        try successorBytes.write(to: successorURL)
        let successorHash = try MediaHash.sha256(fileAt: successorURL)
        let successorID = try RevisionID.derive(downloadedAudioContentHash: successorHash)
        let successor = try AudioRevision(
            itemID: episodeID, revisionID: successorID, durationSeconds: 58,
            byteCount: Int64(successorBytes.count), contentHash: successorHash, mediaType: "audio/mpeg",
            createdAt: Timestamp(now.addingTimeInterval(5)), schemaVersion: 3
        )
        let successorTranscript = try Transcript(
            itemID: episodeID, revisionID: successorID, availability: .available,
            text: "Successor transcript", updatedAt: Timestamp(now.addingTimeInterval(5))
        )
        let successorOutcome = PodcastPreparationOutcome(
            episodeID: episodeID, revisionID: successorID, policyDigest: "policy",
            pipelineFingerprint: nil, semanticVersion: PodcastPreparationPipeline.semanticVersion,
            producedAt: Timestamp(now.addingTimeInterval(5))
        )
        let successorDownload = try PodcastDownload(
            episodeID: episodeID, status: .completed, bytesReceived: Int64(successorBytes.count),
            expectedByteCount: Int64(successorBytes.count), localURL: successorURL, contentHash: successorHash,
            updatedAt: Timestamp(now.addingTimeInterval(5))
        )

        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.saveReadyRevision(successor, mediaURL: successorURL)
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.saveReadyRevision(
                successor, mediaURL: successorURL, transcript: successorTranscript
            )
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.saveReadyRevision(
                successor, mediaURL: successorURL, transcript: successorTranscript, outcome: successorOutcome
            )
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.save(transcript: successorTranscript)
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.finalizePodcastDownload(
                revision: successor, mediaURL: successorURL, download: successorDownload, requireEpisode: true
            )
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.replaceReadyRevision(
                successor, mediaURL: successorURL, transcript: successorTranscript,
                download: successorDownload, superseding: originalRevisionID, outcome: successorOutcome
            )
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.savePodcastChapterSource(nil, for: episodeID)
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.savePreparedPodcastChapters(
                [PodcastChapterMark(title: "Changed chapter", startSeconds: 2)],
                for: episodeID, revisionID: originalRevisionID
            )
        }
        await #expect(throws: PreparationAuthorityError.localWorkFrozen) {
            try await store.clearPreparationJournal(for: requestID)
        }

        #expect(try await store.readyRevision(for: episodeID)?.revision == originalRevision)
        #expect(try await store.revisions(for: episodeID).map(\.revisionID) == [originalRevisionID])
        #expect(try await store.latestTranscript(for: episodeID) == originalTranscript)
        #expect(await store.preparedPodcastChapters(for: episodeID, revisionID: originalRevisionID)?.chapters
            == [originalChapter])
        #expect(await store.podcastChapterSource(for: episodeID) == chapterSource)
        #expect(try await store.preparationJournal(for: requestID) == [priorEntry])
    }
}

private actor AuthorityWorkerStartProbe: PodcastPipelineRunning {
    private var starts = 0

    func run(request: Data, onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void) async throws -> Data {
        starts += 1
        return Data()
    }

    func startCount() -> Int { starts }
}

private actor AuthorityStageStartProbe {
    private var starts = 0
    func markStarted() { starts += 1 }
    func startCount() -> Int { starts }
}
