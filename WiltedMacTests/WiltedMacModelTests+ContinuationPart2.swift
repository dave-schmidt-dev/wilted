import CryptoKit
import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

extension WiltedMacModelTests {
    /// A manual "Play" throws out of `loadQueuedEpisode` before
    /// `podcastStateHandler` ever runs, so the auto-advance fault repair never
    /// fires on this path -- it needs its own repair in `playEpisode`'s catch.
    func testManuallyPlayingAnEpisodeWithMissingMediaDisablesItImmediately() async throws {
        let directory = temporaryDirectory("manual-play-media-missing")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/manual-play-missing.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let enclosureURL = try XCTUnwrap(URL(string: "https://media.example.test/manual-play-missing-1.mp3"))
        let episodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "manual-play-missing-1", enclosureURL: enclosureURL
        )

        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Manual Play", createdAt: created
                ))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await Self.addReadyEpisode(
                    episodeID, guid: "manual-play-missing-1", feedID: feedID, feedURL: feedURL,
                    enclosureURL: enclosureURL, publishedAt: created.date,
                    directory: directory, store: store, created: created
                )
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        try FileManager.default.removeItem(
            at: directory.appendingPathComponent("manual-play-missing-1.m4a")
        )

        let episode = try XCTUnwrap(model.episodes.first { $0.id == episodeID.rawValue })
        model.playEpisode(episode)
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)

        let repaired = try XCTUnwrap(model.episodes.first { $0.id == episodeID.rawValue })
        XCTAssertFalse(repaired.isReadyMediaAvailable,
                       "a manual play that throws podcastMediaUnavailable must flip the flag without a reload")
        XCTAssertFalse(model.canPlayEpisode(repaired))
        XCTAssertNotNil(model.playbackError)
    }

    /// Symmetric to the manual-play test above: pressing Next also throws out of
    /// `loadQueuedEpisode` before `podcastStateHandler` ever runs, so
    /// `navigatePodcastQueue`'s own catch block is the only place that can repair
    /// the flag for this path. The second case puts a downloaded but unprepared
    /// episode between the current one and the missing one: Next skips it and
    /// fails deterministically on the missing episode behind it.
    func testManuallySkippingToAnEpisodeWithMissingMediaDisablesItImmediately() async throws {
        for (label, slug, unpreparedMiddle) in [
            ("the next episode's media is missing", "manual-skip-missing", false),
            ("an unprepared episode sits before the one whose media is missing", "manual-skip-abc-missing", true),
        ] {
            do {
                try await assertManualNextRepairsMissingMedia(
                    label: label, slug: slug, unpreparedMiddle: unpreparedMiddle
                )
            } catch {
                XCTFail("[\(label)] threw \(error)")
            }
        }
    }

    private func assertManualNextRepairsMissingMedia(
        label: String, slug: String, unpreparedMiddle: Bool
    ) async throws {
        let directory = temporaryDirectory(slug)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/\(slug).xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let lastNumber = unpreparedMiddle ? 3 : 2
        var enclosuresBuilt: [Int: URL] = [:]
        var idsBuilt: [Int: ItemID] = [:]
        for number in 1...lastNumber {
            let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/\(slug)-\(number).mp3"))
            enclosuresBuilt[number] = enclosure
            idsBuilt[number] = try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "\(slug)-\(number)", enclosureURL: enclosure
            )
        }
        let enclosures = enclosuresBuilt
        let ids = idsBuilt
        let firstID = try XCTUnwrap(ids[1])
        let lastID = try XCTUnwrap(ids[lastNumber])

        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Manual Skip", createdAt: created
                ))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                for number in 1...lastNumber {
                    let id = try XCTUnwrap(ids[number])
                    let enclosure = try XCTUnwrap(enclosures[number])
                    let published = created.date.addingTimeInterval(TimeInterval((number - 1) * 60))
                    if unpreparedMiddle && number == 2 {
                        try await Self.addDownloadedUnpreparedEpisode(
                            id, guid: "\(slug)-\(number)", feedID: feedID, feedURL: feedURL,
                            enclosureURL: enclosure, publishedAt: published,
                            directory: directory, store: store, created: created
                        )
                    } else {
                        try await Self.addReadyEpisode(
                            id, guid: "\(slug)-\(number)", feedID: feedID, feedURL: feedURL,
                            enclosureURL: enclosure, publishedAt: published,
                            directory: directory, store: store, created: created
                        )
                    }
                }
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.libraryOrder = .oldest
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let first = try XCTUnwrap(model.episodes.first { $0.id == firstID.rawValue })
        model.playEpisode(first)
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)
        XCTAssertEqual(model.currentEpisode?.id, firstID.rawValue, "[\(label)] the first episode is playing")

        // `playEpisode` only enqueues the episode it plays -- the controller's
        // own queue, not the Larder-wide search `simulatePodcastPlaybackReachedEndForTesting`
        // uses -- so the others must be enqueued explicitly for `nextPlayback` to reach them.
        for number in 2...lastNumber {
            let queued = try XCTUnwrap(model.episodes.first { $0.id == ids[number]?.rawValue })
            model.addEpisodeToUpNext(queued)
        }
        try await settle(model)
        XCTAssertTrue(model.canSelectNextEpisode,
                      "[\(label)] the last episode's media is still on disk and queued, so Next must be enabled going in")

        try FileManager.default.removeItem(
            at: directory.appendingPathComponent("\(slug)-\(lastNumber).m4a")
        )

        model.nextPlayback()
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)

        let repaired = try XCTUnwrap(model.episodes.first { $0.id == lastID.rawValue })
        XCTAssertFalse(repaired.isReadyMediaAvailable,
                       "[\(label)] a manual skip that throws podcastMediaUnavailable must flip the flag without a reload")
        XCTAssertFalse(model.canPlayEpisode(repaired), "[\(label)] the repaired episode cannot be played")
        XCTAssertNotNil(model.playbackError, "[\(label)] the failure is reported")
    }

    /// `canSelectNextEpisode`'s third gate, added alongside the other two media
    /// availability checks in this phase, had no direct coverage: this puts a
    /// missing-media episode at exactly the queue slot the property inspects.
    /// The Previous direction is the same body mirrored, with the queue order
    /// swapped.
    func testCanSelectNextEpisodeIsFalseWhenTheQueuedSuccessorsMediaIsMissing() {
        let cases: [(label: String, missingAfterCurrent: Bool)] = [
            ("next: the queued successor's media is missing", true),
            ("previous: the queued predecessor's media is missing", false),
        ]
        for (label, missingAfterCurrent) in cases {
            let root = temporaryDirectory("can-select-media-missing")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let currentID = "item-" + String(repeating: missingAfterCurrent ? "1" : "2", count: 64)
            let missingID = "item-" + String(repeating: missingAfterCurrent ? "2" : "1", count: 64)
            let model = WiltedMacModel(
                arguments: ["--wilted-ui-fixture-ready"],
                stateDirectoryOverride: root,
                preferences: WiltedMacTestPreferences.ephemeral()
            )
            let current = WiltedMacEpisode(
                id: currentID, title: "Current", feedTitle: "Fixtures", summary: "Fixture",
                artworkURL: nil, releasedAt: Date(timeIntervalSince1970: missingAfterCurrent ? 100 : 200),
                durationSeconds: 600, playbackSeconds: 12, downloadState: .completed,
                preparationState: .prepared(summary: "Ready · transcript synced")
            )
            let missing = WiltedMacEpisode(
                id: missingID, title: "Missing", feedTitle: "Fixtures", summary: "Fixture",
                artworkURL: nil, releasedAt: Date(timeIntervalSince1970: missingAfterCurrent ? 200 : 100),
                durationSeconds: 600, playbackSeconds: 0, downloadState: .completed,
                preparationState: .prepared(summary: "Ready · transcript synced"),
                isReadyMediaAvailable: false
            )
            model.installEpisodeForTesting(missing)
            model.installPlaybackStateForTesting(
                episode: current, isPlaying: true, position: 12, duration: 600,
                queue: missingAfterCurrent ? [currentID, missingID] : [missingID, currentID]
            )

            if missingAfterCurrent {
                XCTAssertFalse(model.canSelectNextEpisode,
                               "[\(label)] advancing to it must be disallowed")
            } else {
                XCTAssertFalse(model.canSelectPreviousEpisode,
                               "[\(label)] selecting it must be disallowed")
            }
        }
    }

    func testManualAndRemoteNextWithABCSkipsRetiredReadyBAndAdvancesToC() async throws {
        let directory = temporaryDirectory("manual-skip-abc-retired")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/manual-skip-abc-retired.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let firstEnclosure = try XCTUnwrap(URL(string: "https://media.example.test/manual-skip-abc-retired-1.mp3"))
        let secondEnclosure = try XCTUnwrap(URL(string: "https://media.example.test/manual-skip-abc-retired-2.mp3"))
        let thirdEnclosure = try XCTUnwrap(URL(string: "https://media.example.test/manual-skip-abc-retired-3.mp3"))
        let firstID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "manual-skip-abc-retired-1", enclosureURL: firstEnclosure
        )
        let secondID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "manual-skip-abc-retired-2", enclosureURL: secondEnclosure
        )
        let thirdID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "manual-skip-abc-retired-3", enclosureURL: thirdEnclosure
        )

        let sink = ModelTestNowPlayingSink()
        let commands = ModelTestRemoteCommandSource()

        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Manual Skip ABC Retired", createdAt: created
                ))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await Self.addReadyEpisode(
                    firstID, guid: "manual-skip-abc-retired-1", feedID: feedID, feedURL: feedURL,
                    enclosureURL: firstEnclosure, publishedAt: created.date,
                    directory: directory, store: store, created: created
                )
                try await Self.addReadyEpisode(
                    secondID, guid: "manual-skip-abc-retired-2", feedID: feedID, feedURL: feedURL,
                    enclosureURL: secondEnclosure, publishedAt: created.date.addingTimeInterval(60),
                    directory: directory, store: store, created: created
                )
                _ = try await store.retireEpisode(secondID)
                try await Self.addReadyEpisode(
                    thirdID, guid: "manual-skip-abc-retired-3", feedID: feedID, feedURL: feedURL,
                    enclosureURL: thirdEnclosure, publishedAt: created.date.addingTimeInterval(120),
                    directory: directory, store: store, created: created
                )
                return store
            }, nowPlayingSink: sink, remoteCommandSource: commands,
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.libraryOrder = .oldest
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let first = try XCTUnwrap(model.episodes.first { $0.id == firstID.rawValue })
        let second = try XCTUnwrap(model.episodes.first { $0.id == secondID.rawValue })
        let third = try XCTUnwrap(model.episodes.first { $0.id == thirdID.rawValue })

        XCTAssertTrue(model.canPlayEpisode(first))
        XCTAssertFalse(model.canPlayEpisode(second), "retired ready B must not be playable")
        XCTAssertTrue(model.canPlayEpisode(third))

        model.playEpisode(first)
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)
        XCTAssertEqual(model.currentEpisode?.id, firstID.rawValue)

        // Seed the historical queue shape explicitly; normal Add correctly
        // refuses retired B and Remove now owns manual completion.
        model.larderSort = .custom
        try await model.store?.replacePodcastQueue(PodcastQueueState(
            episodeIDs: [firstID, secondID, thirdID], currentEpisodeID: firstID))
        await model.refreshPodcastQueueState()

        XCTAssertTrue(model.canSelectNextEpisode,
                      "C is ready and queued after retired B, so Next must be enabled")
        model.publishNowPlaying(force: true)
        XCTAssertEqual(commands.availability.last?.hasNext, true)

        // Remote Next command must skip retired ready B and advance directly to C
        commands.send(.nextTrack)
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)

        XCTAssertEqual(model.currentEpisode?.id, thirdID.rawValue,
                       "remote Next must skip retired B and advance directly to C")
        XCTAssertNil(model.playbackError)

        // When only retired B is queued after current, Next must be disabled
        try await model.store?.replacePodcastQueue(PodcastQueueState(
            episodeIDs: [firstID, thirdID, secondID], currentEpisodeID: thirdID))
        await model.refreshPodcastQueueState()
        XCTAssertEqual(model.podcastQueueIDs.last, second.id,
                       "B must be after current C to exercise retired Next eligibility")
        XCTAssertFalse(model.canSelectNextEpisode,
                       "only retired B is after current, so Next must be disabled")
        model.publishNowPlaying(force: true)
        XCTAssertEqual(commands.availability.last?.hasNext, false)

        commands.send(.nextTrack)
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)
        XCTAssertEqual(model.currentEpisode?.id, thirdID.rawValue)

        model.nextPlayback()
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)
        XCTAssertEqual(model.currentEpisode?.id, thirdID.rawValue)

        // Restoring B must make it eligible again
        model.restoreSkippedFeedEpisode(second)
        await waitForFeedDecisionWriters(model)

        let restoredSecond = try XCTUnwrap(model.episodes.first { $0.id == secondID.rawValue })
        XCTAssertNil(restoredSecond.retiredAt)
        XCTAssertNil(restoredSecond.removalKind)
        // W-INV-025: retiring B reclaimed its audio, so a restored B is back on
        // the shelf but must be downloaded again before it is playable.
        XCTAssertFalse(model.canPlayEpisode(restoredSecond), "restored B has no audio until it is downloaded again")
        let redownloadStore = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        try await Self.addReadyEpisode(
            secondID, guid: "manual-skip-abc-retired-2", feedID: feedID, feedURL: feedURL,
            enclosureURL: secondEnclosure, publishedAt: created.date.addingTimeInterval(60),
            directory: directory, store: redownloadStore, created: Timestamp(Date())
        )
        // Preparing again is what proves the new audio; the outcome row went
        // with the revision it described.
        let redownloadedRevision = try await redownloadStore.readyRevision(for: secondID)
        try await redownloadStore.savePreparationOutcome(PodcastPreparationOutcome(
            episodeID: secondID, revisionID: try XCTUnwrap(redownloadedRevision?.revision.revisionID),
            policyDigest: "d", pipelineFingerprint: "f", semanticVersion: "v", producedAt: Timestamp(Date())
        ))
        await model.reloadLibraryRowsForTesting()
        let redownloadedSecond = try XCTUnwrap(model.episodes.first { $0.id == secondID.rawValue })
        XCTAssertTrue(model.canPlayEpisode(redownloadedSecond), "re-downloaded B must be playable again")
        XCTAssertTrue(model.canSelectNextEpisode, "restoring B makes Next enabled again")
        model.publishNowPlaying(force: true)
        XCTAssertEqual(commands.availability.last?.hasNext, true)

        model.nextPlayback()
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)
        XCTAssertEqual(model.currentEpisode?.id, secondID.rawValue, "manual Next now advances to restored B")
    }

}
