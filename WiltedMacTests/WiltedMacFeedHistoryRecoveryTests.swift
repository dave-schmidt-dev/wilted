import Foundation
import SwiftUI
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

/// History recovery on the Mac: Restore requeues the matching row once without
/// starting playback, Play resumes from the saved ready-revision position,
/// completion/dismissal/restore boundaries reach the private journal, and the
/// row's unfinished label and timeline draw only recorded facts.
@MainActor
final class WiltedMacFeedHistoryRecoveryTests: XCTestCase {
    private struct Fixture {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        let episodeID: ItemID
        let revisionID: RevisionID
        let mediaURL: URL
        let journal: WiltedMacPlaybackJournal
        let backend: WiltedMacScriptedBackend
    }

    func testHistoryRestoreRequeuesOnceWithoutStartingPlayback() async throws {
        let fixture = try await makeFixture("restore-queue", completed: true)
        let loader = WiltedMacFeedHistoryLoader(preferences: fixture.model.preferences)
        loader.useStore(of: fixture.model)
        await loader.start(feedID: nil)
        let row = try XCTUnwrap(loader.rows.first { $0.episodeID == fixture.episodeID })
        XCTAssertEqual(row.resumePositionSeconds, 145)
        XCTAssertEqual(row.playableDurationSeconds, 600)

        let record = WiltedMacFeedHistoryRecord(row: row, feedTitle: "Recovery Show")
        XCTAssertTrue(record.isUnfinished, "a partial saved position is still unfinished after manual completion")
        loader.restore(record, model: fixture.model)
        XCTAssertTrue(loader.restoringIDs.contains(fixture.episodeID.rawValue))
        await loader.settle()

        XCTAssertFalse(loader.rows.contains { $0.episodeID == fixture.episodeID })
        let queue = try await fixture.store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [fixture.episodeID])
        XCTAssertNil(queue.currentEpisodeID, "Restore never starts playback or makes itself current")
        XCTAssertFalse(fixture.model.isPlaying)
        XCTAssertNil(fixture.model.currentPodcastEpisodeID)
        XCTAssertEqual(fixture.backend.playCount, 0)
        let ready = try await fixture.store.readyRevision(for: fixture.episodeID)
        XCTAssertEqual(ready?.revisionID, fixture.revisionID, "Restore keeps the retained audio")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.mediaURL.path))
        let restored = try XCTUnwrap(fixture.model.episodes.first { $0.id == fixture.episodeID.rawValue })
        XCTAssertNil(restored.removalKind)
        XCTAssertEqual(restored.presentation.playableDurationSeconds, 600)

        let firstEntries = fixture.journal.entries(for: fixture.episodeID, atOrAfter: .distantPast)
        XCTAssertEqual(firstEntries.filter { $0.record.event == .restore }.count, 1)
        let placements = try await fixture.store.queue()
        let staleEpisode = restored
        fixture.model.restoreSkippedFeedEpisode(staleEpisode)
        await WiltedMacHeadless.drainDecisions(fixture.model)
        let repeatedQueue = try await fixture.store.podcastQueueState()
        XCTAssertEqual(repeatedQueue.episodeIDs, [fixture.episodeID], "a repeated Restore is a no-op")
        let repeatedPlacements = try await fixture.store.queue()
        XCTAssertEqual(repeatedPlacements, placements)
        XCTAssertEqual(
            fixture.journal.entries(for: fixture.episodeID, atOrAfter: .distantPast)
                .filter { $0.record.event == .restore }.count,
            1, "a repeated Restore records no second restore event"
        )
    }

    func testPlayAfterHistoryRestoreResumesFromTheSavedPosition() async throws {
        let fixture = try await makeFixture("restore-play", completed: true)
        let retired = try XCTUnwrap(fixture.model.episodes.first { $0.id == fixture.episodeID.rawValue })
        fixture.model.restoreSkippedFeedEpisode(retired)
        await WiltedMacHeadless.drainDecisions(fixture.model)
        let restored = try XCTUnwrap(fixture.model.episodes.first { $0.id == fixture.episodeID.rawValue })

        fixture.model.playEpisode(restored)
        await fixture.model.waitForPlaybackOperationForTesting()

        XCTAssertEqual(fixture.model.currentPodcastEpisodeID, fixture.episodeID.rawValue)
        XCTAssertTrue(fixture.model.isPlaying)
        XCTAssertEqual(fixture.backend.loadCount, 1)
        XCTAssertEqual(fixture.backend.currentTime, 145, "Play resumes from the ready revision's saved position")
        XCTAssertEqual(fixture.model.playbackPositionSeconds, 145)
        XCTAssertEqual(fixture.model.playback?.revisionID, fixture.revisionID)
    }

    func testManualFinishAndNaturalEndWriteTheirJournalFinishCauses() async throws {
        let manual = try await makeFixture("journal-explicit", completed: false)
        let liveEpisode = try XCTUnwrap(manual.model.episodes.first { $0.id == manual.episodeID.rawValue })
        manual.model.finishEpisodes([liveEpisode])
        await manual.model.waitForPodcastOperations()
        let explicit = manual.journal.entries(for: manual.episodeID, atOrAfter: .distantPast)
        XCTAssertTrue(explicit.contains { $0.record.event == .finish && $0.record.cause == .explicit },
                      "manual finish writes event=finish cause=explicit")

        let natural = try await makeFixture("journal-natural", completed: false, queueCurrent: true)
        let episode = try XCTUnwrap(natural.model.episodes.first { $0.id == natural.episodeID.rawValue })
        natural.model.playEpisode(episode)
        await natural.model.waitForPlaybackOperationForTesting()
        await natural.model.simulatePodcastPlaybackReachedEndForTesting()
        natural.model.simulatePodcastPlaybackFinishedForTesting()
        await natural.model.waitForPlaybackOperationForTesting()
        await natural.model.waitForPodcastOperations()
        let ended = natural.journal.entries(for: natural.episodeID, atOrAfter: .distantPast)
        XCTAssertTrue(ended.contains { $0.record.event == .finish && $0.record.cause == .naturalEnd },
                      "the natural-end completion writes event=finish cause=natural-end")
        let removal = try await natural.store.removalKind(for: natural.episodeID)
        XCTAssertEqual(removal, .retired)
    }

    func testDismissalAndRestoreWriteRemoveAndRestoreJournalEvents() async throws {
        let fixture = try await makeFixture("journal-dismiss", completed: false)
        let episode = try XCTUnwrap(fixture.model.episodes.first { $0.id == fixture.episodeID.rawValue })
        let dismissed = await fixture.model.dismissEpisode(episode)
        XCTAssertTrue(dismissed)
        let removal = fixture.journal.entries(for: fixture.episodeID, atOrAfter: .distantPast)
        XCTAssertTrue(removal.contains { $0.record.event == .remove })

        let dismissal = try XCTUnwrap(fixture.model.dismissedEpisodes.first { $0.id == fixture.episodeID.rawValue })
        fixture.model.restoreEpisode(dismissal)
        await fixture.model.waitForPodcastOperations()
        let restored = fixture.journal.entries(for: fixture.episodeID, atOrAfter: .distantPast)
        XCTAssertTrue(restored.contains { $0.record.event == .restore })
        let queue = try await fixture.store.podcastQueueState()
        XCTAssertFalse(queue.episodeIDs.contains(fixture.episodeID),
                       "only History's Restore queues; a restore from elsewhere leaves the queue alone")
        XCTAssertNil(queue.currentEpisodeID)
    }

    func testFeedsSkipWritesARemoveJournalEvent() async throws {
        let fixture = try await makeFixture("journal-skip", completed: false)
        let episode = try XCTUnwrap(fixture.model.episodes.first { $0.id == fixture.episodeID.rawValue })

        fixture.model.decideFeedEpisodes(.skip, episodes: [episode])
        await WiltedMacHeadless.drainDecisions(fixture.model)

        let entries = fixture.journal.entries(for: fixture.episodeID, atOrAfter: .distantPast)
        XCTAssertEqual(entries.filter { $0.record.event == .remove }.count, 1, "the Feeds Skip is journalled once")
    }

    func testTimelineMergesFactsAndJournalAndDropsPreGenerationLines() throws {
        let episodeID = try ItemID(rawValue: "timeline-episode")
        let generation = Date(timeIntervalSince1970: 1_700_000_000)
        let revisionID = try RevisionID(rawValue: "rev-timeline")
        let facts = LocalLibraryStore.HistoryTimelineFacts(
            episodeID: episodeID, generationDate: Timestamp(generation),
            retiredAt: Timestamp(generation.addingTimeInterval(100)), removalKind: .retired,
            completedAt: Timestamp(generation.addingTimeInterval(80)),
            manualCompletionReceipts: [Timestamp(generation.addingTimeInterval(90))],
            savedPlayback: .init(
                revisionID: revisionID, positionSeconds: 45, durationSeconds: 90,
                deviceID: "phone-device", updatedAt: Timestamp(generation.addingTimeInterval(20)),
                completed: false
            )
        )
        let tag = PlaybackJournalRecord.itemTag(episodeID)
        let earlier = WiltedMacPlaybackJournalEntry(
            timestamp: generation.addingTimeInterval(-5), itemTag: tag,
            record: PlaybackJournalRecord(source: .mac, event: .start, positionSeconds: 5)
        )
        let after = WiltedMacPlaybackJournalEntry(
            timestamp: generation.addingTimeInterval(50), itemTag: tag,
            record: PlaybackJournalRecord(
                source: .mac, event: .finish, positionSeconds: 60, cause: .naturalEnd
            )
        )
        let events = WiltedMacFeedHistoryEvents.events(for: facts, journal: [earlier, after])
        XCTAssertEqual(events.map(\.title), [
            "Playback saved", "Reached the end", "Listening completed",
            "Manual finish recorded", "Removed from feed",
        ])
        XCTAssertEqual(events[0].device, "phone-device")
        XCTAssertNil(events[0].source)
        XCTAssertEqual(events[0].detailLabel, "phone-device · At 45s")
        XCTAssertEqual(events[1].source, .mac)
        XCTAssertEqual(events[1].positionSeconds, 60)
        XCTAssertEqual(events[1].detailLabel, "Mac · At 1m 00s")
        XCTAssertNil(events[2].device)
        XCTAssertNil(events[2].source)
        XCTAssertNil(events[2].positionSeconds)
        XCTAssertNil(events[2].detailLabel, "a fact with nothing recorded shows no invented detail")
    }

    func testHistoryRowViewDrawsUnfinishedLabelProgressAndExpandedEvents() throws {
        let episodeID = try ItemID(rawValue: "ui-history-episode")
        let feedID = try ItemID(rawValue: "ui-history-feed")
        let row = LocalLibraryStore.HistoryRow(
            episodeID: episodeID, title: "Partial Episode", feedID: feedID,
            publishedTime: Timestamp(Date(timeIntervalSince1970: 1_700_000_000)),
            durationSeconds: 600, retiredAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_100)),
            removalKind: .retired, status: .played, ruleID: nil,
            resumePositionSeconds: 145, playableDurationSeconds: 600
        )
        let record = WiltedMacFeedHistoryRecord(row: row, feedTitle: "History show")
        XCTAssertTrue(record.isUnfinished)
        XCTAssertEqual(record.progressLabel, "Resume at 2m 25s of 10m 00s")
        let labels = try WiltedMacHeadless.recognizedText(
            VStack(alignment: .leading) {
                WiltedMacFeedHistoryUnfinishedLabel(record: record)
                WiltedMacFeedHistoryProgressLabel(record: record)
            },
            size: CGSize(width: 460, height: 140)
        ).joined(separator: " ")
        XCTAssertTrue(labels.contains("Unfinished"), labels)
        XCTAssertTrue(labels.contains("Resume at 2m 25s of 10m 00s"), labels)

        let event = WiltedMacFeedHistoryEvent(
            id: "event-0", date: Date(timeIntervalSince1970: 1_700_000_050),
            title: "Reached the end", device: nil, source: .mac, positionSeconds: nil
        )
        let drawn = try WiltedMacHeadless.recognizedText(
            WiltedMacFeedHistoryEventsView(record: record, events: [event]),
            size: CGSize(width: 520, height: 180)
        ).joined(separator: " ")
        XCTAssertTrue(drawn.contains("Reached the end"), drawn)
        XCTAssertTrue(drawn.contains("Mac"), drawn)
        XCTAssertFalse(drawn.contains("At "), "unrecorded position shows no value")

        let history = try WiltedMacHeadless.viewSource("WiltedMacFeedHistoryView.swift")
        XCTAssertTrue(history.contains("WiltedMacFeedHistoryUnfinishedLabel(record: record)"))
        XCTAssertTrue(history.contains("WiltedMacFeedHistoryProgressLabel(record: record)"))
        XCTAssertTrue(history.contains("WiltedMacFeedHistoryEventsDisclosure(record: record, model: model)"))
        let events = try WiltedMacHeadless.viewSource("WiltedMacFeedHistoryEvents.swift")
        XCTAssertTrue(events.contains("DisclosureGroup(isExpanded: $isExpanded)"))
        XCTAssertTrue(events.contains("wilted-feed-history-events-toggle-\\(record.id)"))
        XCTAssertTrue(events.contains("wilted-feed-history-unfinished-\\(record.id)"))
        XCTAssertTrue(events.contains("wilted-feed-history-progress-\\(record.id)"))
    }

    // MARK: - Fixture

    private func makeFixture(
        _ suffix: String, completed: Bool, queueCurrent: Bool = false
    ) async throws -> Fixture {
        let directory = wiltedTemporaryDirectory("history-recovery-\(suffix)")
        let feedURL = URL(string: "https://podcasts.example.test/history-recovery-\(suffix).xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let enclosureURL = URL(string: "https://media.example.test/history-recovery-\(suffix).mp3")!
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "guid-\(suffix)", enclosureURL: enclosureURL
        )
        let revisionID = try RevisionID(rawValue: "rev-\(suffix)")
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Recovery Show", createdAt: created
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        try await store.save(episode: PodcastEpisode(
            itemID: episodeID, feedID: feedID, feedURL: feedURL, rssGUID: "guid-\(suffix)",
            title: "Recovery Episode", publishedTime: created, enclosureURL: enclosureURL,
            enclosureMediaType: "audio/mpeg", createdAt: created
        ))
        let mediaURL = directory.appendingPathComponent("\(suffix).m4a")
        try Data(repeating: 0x42, count: 512).write(to: mediaURL)
        let revision = try AudioRevision(
            itemID: episodeID, revisionID: revisionID, durationSeconds: 600, byteCount: 512,
            contentHash: "sha256:" + String(repeating: "b", count: 64), mediaType: "audio/mp4",
            createdAt: created, schemaVersion: 1
        )
        let download = try PodcastDownload(
            episodeID: episodeID, status: .completed, bytesReceived: 512, expectedByteCount: 512,
            localURL: mediaURL, contentHash: revision.contentHash, updatedAt: created
        )
        try await store.finalizePodcastDownload(revision: revision, mediaURL: mediaURL, download: download)
        try await store.savePreparationOutcome(PodcastPreparationOutcome(
            episodeID: episodeID, revisionID: revisionID, policyDigest: "digest",
            pipelineFingerprint: "fingerprint", semanticVersion: "1.0.0", producedAt: created,
            eligibility: .current
        ))
        try await store.save(playback: try PlaybackState(
            itemID: episodeID, revisionID: revisionID, sessionID: "saved-session", sequence: 1,
            positionSeconds: 145, durationSeconds: 600, completed: false, intent: .progress,
            deviceID: "phone-device", updatedAt: created
        ))
        if completed {
            let finishedAt = Timestamp(created.date.addingTimeInterval(100))
            _ = try await store.manuallyCompleteEpisodes([episodeID], at: finishedAt, localNow: finishedAt.date)
        }
        if queueCurrent {
            try await store.replacePodcastQueue(try PodcastQueueState(
                episodeIDs: [episodeID], currentEpisodeID: episodeID
            ))
        }
        let journalURL = directory.appendingPathComponent("logs/playback-v2/playback-journal.log")
        let journal = WiltedMacPlaybackJournal(url: journalURL, logLine: { _ in })
        let backend = WiltedMacScriptedBackend()
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { _ in store },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        let priorJournal = WiltedMacPlaybackJournal.launch
        WiltedMacPlaybackJournal.launch = journal
        addTeardownBlock { @MainActor in WiltedMacPlaybackJournal.launch = priorJournal }
        model.startupStepObserverForTesting = { [weak model] step in
            if step == .restoringPlayback { model?.installPlaybackBackendForTesting(backend) }
        }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        addTeardownBlock { await model.close() }
        return Fixture(
            model: model, store: store, episodeID: episodeID, revisionID: revisionID,
            mediaURL: mediaURL, journal: journal, backend: backend
        )
    }
}
