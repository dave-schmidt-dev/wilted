import Foundation
import SwiftData
import XCTest
import WiltedDomain
@testable import WiltedProducer

/// History recovery: rows name the exact ready-revision position Play resumes
/// from, timeline facts stay inside the episode's current generation, search
/// also matches subscribed show names, and Restore requeues one logical row
/// once without touching unassociated siblings.
final class LocalLibraryHistoryRecoveryTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDown() {
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        super.tearDown()
    }

    func testPartialPlaybackThenCompletionOnAnotherDeviceShowsResumePositionDurationAndFacts() async throws {
        let (store, directory) = try makeStore()
        let feed = try Feed("partial", title: "Partial Show")
        let episode = try feed.episode("partial-ep", title: "Partial Episode")
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        try await saveFeed(feed, subscription: true, in: store)
        try await store.save(episode: episode)
        let revision = try await installReadyRevision(
            store: store, episode: episode, duration: 600, createdAt: created, directory: directory
        )
        try await store.save(playback: try PlaybackState(
            itemID: episode.itemID, revisionID: revision.revisionID, sessionID: "phone-session",
            sequence: 1, positionSeconds: 150, durationSeconds: 600, completed: false,
            intent: .progress, deviceID: "phone-device", updatedAt: Timestamp(created.date.addingTimeInterval(10))
        ))
        let completedAt = Timestamp(created.date.addingTimeInterval(100))
        try await store.saveListening(PodcastListeningState(
            episodeID: episode.itemID, completedAt: completedAt,
            lastRevisionID: revision.revisionID, updatedAt: completedAt
        ))
        let finishedAt = Timestamp(created.date.addingTimeInterval(200))
        let completion = try await store.manuallyCompleteEpisodes(
            [episode.itemID], at: finishedAt, localNow: finishedAt.date
        )
        XCTAssertEqual(completion.committed, [episode.itemID])

        let page = try await store.historyPage(feedID: feed.id, limit: 10)
        let row = try XCTUnwrap(page.rows.first)
        XCTAssertEqual(row.episodeID, episode.itemID)
        XCTAssertEqual(row.status, .played, "completion on another device survives the Mac finish")
        XCTAssertEqual(row.resumePositionSeconds, 150, "the ready revision's saved position, not another revision's")
        XCTAssertEqual(row.playableDurationSeconds, 600)

        let factsByID = try await store.historyTimelineFacts(for: [episode.itemID])
        let facts = try XCTUnwrap(factsByID[episode.itemID])
        XCTAssertEqual(facts.generationDate, created)
        XCTAssertEqual(facts.retiredAt, finishedAt)
        XCTAssertEqual(facts.completedAt, completedAt)
        XCTAssertEqual(facts.manualCompletionReceipts, [finishedAt])
        let playback = try XCTUnwrap(facts.savedPlayback)
        XCTAssertEqual(playback.deviceID, "phone-device")
        XCTAssertEqual(playback.positionSeconds, 150)
        XCTAssertEqual(playback.durationSeconds, 600)
        XCTAssertEqual(playback.updatedAt, Timestamp(created.date.addingTimeInterval(10)))
        XCTAssertEqual(playback.completed, false)

        let restoredAt = Timestamp(created.date.addingTimeInterval(300))
        let restored = try await store.restoreEpisodes([episode.itemID], at: restoredAt.date)
        try await store.requeueRestoredEpisodes([episode.itemID], at: restoredAt.date)
        XCTAssertEqual(restored.committed, [episode.itemID])
        let retained = try await store.readyRevision(for: episode.itemID)
        XCTAssertEqual(retained?.revisionID, revision.revisionID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: retained!.mediaURL.path))
        let listening = try await store.listeningState(for: episode.itemID)
        XCTAssertEqual(listening?.completedAt, completedAt, "Restore never erases the prior completion")
        let queue = try await store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [episode.itemID])
        XCTAssertNil(queue.currentEpisodeID, "Restore never starts playback")
    }

    func testGenuineEndShowsCompletedProgressAndCompletionFact() async throws {
        let (store, directory) = try makeStore()
        let feed = try Feed("genuine", title: "Genuine Show")
        let episode = try feed.episode("genuine-ep", title: "Genuine End")
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        try await saveFeed(feed, subscription: true, in: store)
        try await store.save(episode: episode)
        let revision = try await installReadyRevision(
            store: store, episode: episode, duration: 300, createdAt: created, directory: directory
        )
        let endedAt = Timestamp(created.date.addingTimeInterval(60))
        try await store.save(playback: try PlaybackState(
            itemID: episode.itemID, revisionID: revision.revisionID, sessionID: "mac-session",
            sequence: 2, positionSeconds: 300, durationSeconds: 300, completed: true,
            intent: .progress, deviceID: "mac-device", updatedAt: endedAt
        ), listening: PodcastListeningState(
            episodeID: episode.itemID, completedAt: endedAt,
            lastRevisionID: revision.revisionID, updatedAt: endedAt
        ))
        try await store.retireCompletedEpisodesMissingRetirement()

        let page = try await store.historyPage(feedID: feed.id, limit: 10)
        let row = try XCTUnwrap(page.rows.first)
        XCTAssertEqual(row.episodeID, episode.itemID)
        XCTAssertEqual(row.status, .played)
        XCTAssertEqual(row.resumePositionSeconds, 300)
        XCTAssertEqual(row.playableDurationSeconds, 300)
        let factsByID = try await store.historyTimelineFacts(for: [episode.itemID])
        let facts = try XCTUnwrap(factsByID[episode.itemID])
        XCTAssertNotNil(facts.retiredAt)
        XCTAssertEqual(facts.removalKind, .retired)
        XCTAssertEqual(facts.completedAt, endedAt)
        XCTAssertTrue(facts.manualCompletionReceipts.isEmpty, "a genuine end writes no manual undo receipt")
        let playback = try XCTUnwrap(facts.savedPlayback)
        XCTAssertEqual(playback.completed, true)
        XCTAssertEqual(playback.positionSeconds, 300)
    }

    func testMissingReadyRevisionOrPlaybackOmitsProgressWithoutCrashing() async throws {
        let (store, directory) = try makeStore()
        let feed = try Feed("missing", title: "Missing Details")
        let noRevision = try feed.episode("no-revision", title: "No Revision")
        let noPlayback = try feed.episode("no-playback", title: "No Playback")
        let noReady = try feed.episode("no-ready", title: "No Ready Revision")
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        try await saveFeed(feed, subscription: true, in: store)
        for episode in [noRevision, noPlayback, noReady] { try await store.save(episode: episode) }
        _ = try await installReadyRevision(
            store: store, episode: noPlayback, duration: 240, createdAt: created, directory: directory
        )
        let missingRevision = try RevisionID(rawValue: "missing-ready-revision")
        try await store.save(playback: try PlaybackState(
            itemID: noReady.itemID, revisionID: missingRevision, sessionID: "orphan-session",
            sequence: 1, positionSeconds: 50, durationSeconds: 100, completed: false,
            intent: .progress, deviceID: "phone-device", updatedAt: created
        ))
        let finishedAt = Timestamp(created.date.addingTimeInterval(100))
        _ = try await store.manuallyCompleteEpisodes(
            [noRevision.itemID, noPlayback.itemID, noReady.itemID],
            at: finishedAt, localNow: finishedAt.date
        )

        let page = try await store.historyPage(feedID: feed.id, limit: 10)
        XCTAssertEqual(page.total, 3)
        let byID = Dictionary(uniqueKeysWithValues: page.rows.map { ($0.episodeID, $0) })
        for id in [noRevision.itemID, noPlayback.itemID, noReady.itemID] {
            let row = try XCTUnwrap(byID[id])
            XCTAssertNil(row.resumePositionSeconds, "\(row.title) has no ready-revision playback")
            XCTAssertNil(row.playableDurationSeconds, "\(row.title) hides progress when either side is missing")
            let factsByID = try await store.historyTimelineFacts(for: [id])
            let facts = try XCTUnwrap(factsByID[id])
            XCTAssertNil(facts.savedPlayback)
            XCTAssertEqual(facts.retiredAt, finishedAt)
            XCTAssertEqual(facts.manualCompletionReceipts, [finishedAt])
        }
    }

    func testLegacyPlayedRowKeepsUnfinishedPositionAndRestorePreservesCompletionAndAudio() async throws {
        let (store, directory) = try makeStore()
        let feed = try Feed("legacy", title: "Legacy Show")
        let episode = try feed.episode("legacy-ep", title: "Legacy Played")
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        try await saveFeed(feed, subscription: true, in: store)
        try await store.save(episode: episode)
        let revision = try await installReadyRevision(
            store: store, episode: episode, duration: 90, createdAt: created, directory: directory
        )
        let savedAt = Timestamp(created.date.addingTimeInterval(20))
        try await store.save(playback: try PlaybackState(
            itemID: episode.itemID, revisionID: revision.revisionID, sessionID: "legacy-session",
            sequence: 1, positionSeconds: 30, durationSeconds: 90, completed: false,
            intent: .progress, deviceID: "phone-device", updatedAt: savedAt
        ))
        let completedAt = Timestamp(created.date.addingTimeInterval(120))
        try await store.saveListening(PodcastListeningState(
            episodeID: episode.itemID, completedAt: completedAt,
            lastRevisionID: nil, updatedAt: completedAt
        ))
        try await store.retireCompletedEpisodesMissingRetirement()

        let page = try await store.historyPage(feedID: feed.id, limit: 10)
        let row = try XCTUnwrap(page.rows.first)
        XCTAssertEqual(row.status, .played, "legacy completion is shown, never erased")
        XCTAssertEqual(row.resumePositionSeconds, 30, "the unfinished position is still what Play resumes from")
        XCTAssertEqual(row.playableDurationSeconds, 90)
        let factsByID = try await store.historyTimelineFacts(for: [episode.itemID])
        let facts = try XCTUnwrap(factsByID[episode.itemID])
        XCTAssertEqual(facts.completedAt, completedAt)
        XCTAssertTrue(facts.manualCompletionReceipts.isEmpty)
        XCTAssertEqual(facts.savedPlayback?.positionSeconds, 30)

        let restored = try await store.restoreEpisodes([episode.itemID], at: completedAt.date.addingTimeInterval(100))
        try await store.requeueRestoredEpisodes([episode.itemID], at: completedAt.date.addingTimeInterval(100))
        XCTAssertEqual(restored.committed, [episode.itemID])
        let listening = try await store.listeningState(for: episode.itemID)
        XCTAssertEqual(listening?.completedAt, completedAt)
        XCTAssertNil(listening?.lastRevisionID, "legacy revision evidence is preserved exactly")
        let ready = try await store.readyRevision(for: episode.itemID)
        XCTAssertEqual(ready?.revisionID, revision.revisionID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready!.mediaURL.path))
        let queue = try await store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [episode.itemID])
        XCTAssertNil(queue.currentEpisodeID)
    }

    func testRecreatedEpisodeGenerationFencesOldCompletionAndReceiptFacts() async throws {
        let (store, directory) = try makeStore()
        let feed = try Feed("recreated", title: "Recreated Show")
        let episode = try feed.episode("recreated-ep", title: "Original Episode")
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        try await saveFeed(feed, subscription: true, in: store)
        try await store.save(episode: episode)
        _ = try await installReadyRevision(
            store: store, episode: episode, duration: 180, createdAt: created, directory: directory
        )
        let oldFinishedAt = Timestamp(created.date.addingTimeInterval(100))
        _ = try await store.manuallyCompleteEpisodes(
            [episode.itemID], at: oldFinishedAt, localNow: oldFinishedAt.date
        )
        _ = try await store.unsubscribeFromPodcast(feedID: feed.id)

        let recreatedAt = Timestamp(created.date.addingTimeInterval(500))
        try await saveFeed(feed, at: recreatedAt, subscription: true, in: store)
        let replacement = try feed.episode("recreated-ep", title: "Recreated Episode", createdAt: recreatedAt)
        try await store.save(episode: replacement)
        try await store.saveListening(PodcastListeningState(
            episodeID: episode.itemID, completedAt: oldFinishedAt,
            lastRevisionID: nil, updatedAt: oldFinishedAt
        ))
        let retiredAt = Timestamp(created.date.addingTimeInterval(600))
        _ = try await store.retireEpisodes([episode.itemID], at: retiredAt)

        let page = try await store.historyPage(feedID: feed.id, limit: 10)
        let row = try XCTUnwrap(page.rows.first)
        XCTAssertEqual(row.episodeID, episode.itemID)
        XCTAssertEqual(row.status, .played, "a retained completion fact still shows, as W-INV-033 requires")
        XCTAssertNil(row.resumePositionSeconds, "an earlier generation's ready revision cannot describe the replacement")
        let factsByID = try await store.historyTimelineFacts(for: [episode.itemID])
        let facts = try XCTUnwrap(factsByID[episode.itemID])
        XCTAssertEqual(facts.generationDate, recreatedAt)
        XCTAssertNil(facts.completedAt, "a completion before the replacement generation is not its event")
        XCTAssertTrue(facts.manualCompletionReceipts.isEmpty, "an earlier receipt cannot attach across generations")
        XCTAssertNil(facts.savedPlayback)
        XCTAssertEqual(facts.retiredAt, retiredAt)

        let oldReceiptRestore = try await store.restoreManualCompletion(
            episode.itemID, at: created.date.addingTimeInterval(700)
        )
        XCTAssertNil(oldReceiptRestore, "the earlier generation's receipt cannot restore its replacement")
        let restored = try await store.restoreEpisodes([episode.itemID], at: retiredAt.date.addingTimeInterval(20))
        try await store.requeueRestoredEpisodes([episode.itemID], at: retiredAt.date.addingTimeInterval(20))
        XCTAssertEqual(restored.committed, [episode.itemID])
        let queue = try await store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [episode.itemID])
        XCTAssertNil(queue.currentEpisodeID)
    }

    func testSearchMatchesEpisodeTitleShowTitleAndOwnerDisplayName() async throws {
        let (store, _) = try makeStore()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let morning = try Feed("morning", title: "Morning Brief")
        let renamed = try Feed("renamed", title: "Evening Report")
        let unsubscribed = try Feed("unsubscribed", title: "Unsubscribed Show")
        let other = try Feed("other", title: "Other Program")
        try await saveFeed(morning, subscription: true, in: store)
        try await saveFeed(renamed, subscription: true, displayName: "Owner Rename", in: store)
        try await store.save(feed: try PodcastFeed(
            itemID: unsubscribed.id, canonicalURL: unsubscribed.url,
            title: unsubscribed.title, createdAt: Timestamp(base)
        ))
        try await saveFeed(other, subscription: true, in: store)

        let a1 = try morning.episode("a1", title: "Episode Alpha", createdAt: Timestamp(base))
        let a2 = try morning.episode("a2", title: "Evening Special", createdAt: Timestamp(base))
        let b1 = try renamed.episode("b1", title: "Episode Beta", createdAt: Timestamp(base))
        let c1 = try unsubscribed.episode("c1", title: "Episode Gamma", createdAt: Timestamp(base))
        let d1 = try other.episode("d1", title: "Morning Briefing Notes", createdAt: Timestamp(base))
        for episode in [a1, a2, b1, c1, d1] { try await store.save(episode: episode) }
        try await store.saveListening(PodcastListeningState(
            episodeID: a1.itemID, completedAt: Timestamp(base.addingTimeInterval(10)),
            lastRevisionID: nil, updatedAt: Timestamp(base.addingTimeInterval(10))
        ))
        let retiredAt = Timestamp(base.addingTimeInterval(20))
        _ = try await store.retireEpisodes([a1, a2, b1, c1, d1].map(\.itemID), at: retiredAt)

        let byShowTitle = try await store.historyPage(feedID: nil, search: "morning", limit: 50)
        XCTAssertEqual(Set(byShowTitle.rows.map(\.episodeID)), Set([a1.itemID, a2.itemID, d1.itemID]))
        XCTAssertEqual(byShowTitle.total, 3)
        let byOwnerName = try await store.historyPage(feedID: nil, search: "rename", limit: 50)
        XCTAssertEqual(byOwnerName.rows.map(\.episodeID), [b1.itemID])
        let byEither = try await store.historyPage(feedID: nil, search: "evening", limit: 50)
        XCTAssertEqual(Set(byEither.rows.map(\.episodeID)), Set([a2.itemID, b1.itemID]),
                       "evening matches the renamed feed's title and a morning-show episode title")
        let feedlessTitle = try await store.historyPage(feedID: nil, search: "gamma", limit: 50)
        XCTAssertEqual(feedlessTitle.rows.map(\.episodeID), [c1.itemID])
        let feedlessShow = try await store.historyPage(feedID: nil, search: "unsubscribed", limit: 50)
        XCTAssertTrue(feedlessShow.rows.isEmpty, "a row whose feed is not a subscription matches by title only")

        let scopedShow = try await store.historyPage(feedID: morning.id, search: "morning", limit: 50)
        XCTAssertEqual(Set(scopedShow.rows.map(\.episodeID)), Set([a1.itemID, a2.itemID]),
                       "a scoped History matches its show name for every row")
        let scopedMiss = try await store.historyPage(feedID: morning.id, search: "rename", limit: 50)
        XCTAssertTrue(scopedMiss.rows.isEmpty)

        let played = try await store.historyPage(feedID: nil, search: "morning", status: .played, limit: 50)
        XCTAssertEqual(played.rows.map(\.episodeID), [a1.itemID])
        XCTAssertEqual(played.total, 1)
        let skipped = try await store.historyPage(feedID: nil, search: "morning", status: .skipped, limit: 50)
        XCTAssertEqual(Set(skipped.rows.map(\.episodeID)), Set([a2.itemID, d1.itemID]))
        XCTAssertEqual(skipped.total, 2)
    }

    func testRepeatedRestoreRequeuesMatchingLogicalEpisodeOnceAndSkipsUnassociatedSibling() async throws {
        let (store, _) = try makeStore()
        let feed = try Feed("restore-queue", title: "Restore Queue")
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        try await saveFeed(feed, subscription: true, in: store)
        let first = try feed.episode("alias-a", title: "Alias A", createdAt: created)
        let second = try feed.episode("alias-b", title: "Alias B", createdAt: created)
        let sibling = try feed.episode("sibling-c", title: "Unassociated Sibling", createdAt: created)
        for episode in [first, second, sibling] { try await store.save(episode: episode) }
        let confirmation = PodcastEpisodePairConfirmation(
            confirmationID: UUID(), feedID: feed.id, first: first.itemID,
            second: second.itemID, confirmedAt: created
        )
        let preview = try await store.previewEpisodeAssociation(
            confirming: confirmation, representativeID: first.itemID
        )
        _ = try await store.applyEpisodeAssociation(preview)
        let retiredAt = Timestamp(created.date.addingTimeInterval(100))
        _ = try await store.retireEpisodes([first.itemID, second.itemID, sibling.itemID], at: retiredAt)

        let before = try await store.historyPage(feedID: feed.id, limit: 10)
        XCTAssertEqual(before.total, 3)

        let restored = try await store.restoreEpisodes([first.itemID], at: retiredAt.date.addingTimeInterval(10))
        try await store.requeueRestoredEpisodes([first.itemID], at: retiredAt.date.addingTimeInterval(10))
        XCTAssertEqual(Set(restored.committed), [first.itemID, second.itemID])
        let afterFirst = try await store.podcastQueueState()
        XCTAssertEqual(afterFirst.episodeIDs, [first.itemID], "one logical queue row for the associated pair")
        XCTAssertNil(afterFirst.currentEpisodeID)
        let placements = try await store.queue()
        let stillRetired = try await store.removalKind(for: sibling.itemID)
        XCTAssertEqual(stillRetired, .retired, "an unassociated sibling is never requeued or restored")

        let repeated = try await store.restoreEpisodes([first.itemID], at: retiredAt.date.addingTimeInterval(20))
        try await store.requeueRestoredEpisodes([first.itemID], at: retiredAt.date.addingTimeInterval(20))
        XCTAssertTrue(repeated.committed.isEmpty, "a repeated Restore is a no-op")
        XCTAssertEqual(Set(repeated.alreadyAtTarget), [first.itemID, second.itemID])
        let afterRepeat = try await store.podcastQueueState()
        XCTAssertEqual(afterRepeat.episodeIDs, [first.itemID])
        let placementsAfterRepeat = try await store.queue()
        XCTAssertEqual(placementsAfterRepeat, placements, "a repeated Restore adds no row and moves nothing")

        let restoredSibling = try await store.restoreEpisodes([sibling.itemID], at: retiredAt.date.addingTimeInterval(30))
        try await store.requeueRestoredEpisodes([sibling.itemID], at: retiredAt.date.addingTimeInterval(30))
        XCTAssertEqual(restoredSibling.committed, [sibling.itemID])
        let afterSibling = try await store.podcastQueueState()
        XCTAssertEqual(afterSibling.episodeIDs, [first.itemID, sibling.itemID],
                       "only the requested logical episode is appended; its unrelated sibling is not paired")
        XCTAssertNil(afterSibling.currentEpisodeID)
    }

    // MARK: - Fixture

    private struct Feed {
        let url: URL
        let id: ItemID
        let title: String

        init(_ slug: String, title: String) throws {
            url = URL(string: "https://podcasts.example.test/history-recovery/\(slug).xml")!
            id = try ItemID.derivePodcastFeed(from: url)
            self.title = title
        }

        func episode(
            _ guid: String, title: String,
            createdAt: Timestamp = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        ) throws -> PodcastEpisode {
            let enclosure = URL(string: "https://cdn.example.test/history-recovery/\(guid).mp3")!
            return try PodcastEpisode(
                itemID: ItemID.derivePodcastEpisode(feedURL: url, rssGUID: guid, enclosureURL: enclosure),
                feedID: id, feedURL: url, rssGUID: guid, title: title,
                publishedTime: createdAt, enclosureURL: enclosure, enclosureMediaType: "audio/mpeg",
                durationSeconds: 120, createdAt: createdAt
            )
        }
    }

    private func makeStore() throws -> (LocalLibraryStore, URL) {
        let directory = OwnedTestTemp.root.appendingPathComponent(
            "wilted-history-recovery-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        return (try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite")), directory)
    }

    private func saveFeed(
        _ feed: Feed, at createdAt: Timestamp = Timestamp(Date(timeIntervalSince1970: 1_700_000_000)),
        subscription: Bool, displayName: String? = nil, in store: LocalLibraryStore
    ) async throws {
        try await store.save(feed: try PodcastFeed(
            itemID: feed.id, canonicalURL: feed.url, title: feed.title, createdAt: createdAt
        ))
        if subscription {
            try await store.save(subscription: PodcastSubscription(
                feedID: feed.id, subscribedAt: createdAt, displayName: displayName
            ))
        }
    }

    private func installReadyRevision(
        store: LocalLibraryStore, episode: PodcastEpisode, duration: Double,
        createdAt: Timestamp, directory: URL
    ) async throws -> AudioRevision {
        let mediaURL = directory.appendingPathComponent("\(episode.rssGUID ?? episode.itemID.rawValue).m4a")
        try Data(repeating: 0x42, count: 512).write(to: mediaURL)
        let revisionID = try RevisionID(rawValue: "rev-\(episode.rssGUID ?? "episode")")
        let revision = try AudioRevision(
            itemID: episode.itemID, revisionID: revisionID, durationSeconds: duration,
            byteCount: 512, contentHash: "sha256:" + String(repeating: "a", count: 64),
            mediaType: "audio/mp4", createdAt: createdAt, schemaVersion: 1
        )
        try await store.finalizePodcastDownload(
            revision: revision, mediaURL: mediaURL,
            download: try PodcastDownload(
                episodeID: episode.itemID, status: .completed, bytesReceived: 512,
                expectedByteCount: 512, localURL: mediaURL, contentHash: revision.contentHash,
                updatedAt: createdAt
            )
        )
        return revision
    }
}
