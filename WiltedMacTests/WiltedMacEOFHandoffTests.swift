import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer
@testable import WiltedMac

@MainActor
extension WiltedMacModelTests {
    func testPauseBeforeRealEOFAdmissionKeepsTheMacQueueOnTheFinishedEpisode() async throws {
        let directory = temporaryDirectory("pause-before-eof-admission")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/pause-before-eof.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let enclosures = try (1...2).map { index in
            try XCTUnwrap(URL(string: "https://media.example.test/pause-before-eof-\(index).mp3"))
        }
        let ids = try (1...2).map { index in
            try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "pause-before-eof-\(index)",
                enclosureURL: enclosures[index - 1])
        }
        let storeCapture = StoreCapture()
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Pause Before EOF", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                for (index, id) in ids.enumerated() {
                    try await Self.addReadyEpisode(
                        id, guid: "pause-before-eof-\(index + 1)", feedID: feedID, feedURL: feedURL,
                        enclosureURL: enclosures[index], publishedAt: created.date,
                        directory: directory, store: store, created: created)
                }
                try await store.replacePodcastQueue(PodcastQueueState(
                    episodeIDs: ids, currentEpisodeID: ids[0]))
                await storeCapture.capture(store)
                return store
            },
            preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let backend = WiltedFixturePlaybackBackend()
        model.installPlaybackBackendForTesting(backend)

        let first = try XCTUnwrap(model.episodes.first { $0.id == ids[0].rawValue })
        model.playLarderEpisode(first)
        await model.waitForPlaybackOperationForTesting()
        try await settle(model)
        XCTAssertEqual(model.currentPodcastEpisodeID, ids[0].rawValue)
        XCTAssertTrue(model.isPlaying)

        model.librarySearchQuery = "not in this feed"
        XCTAssertEqual(model.queuePresentation.nextID, ids[1].rawValue)
        XCTAssertTrue(model.queuePresentation.nextOutsideFilter)
        XCTAssertEqual(model.podcastQueueIDs, ids.map(\.rawValue))
        let generation = backend.loadedGeneration
        let completion = try XCTUnwrap(backend.completionHandler)
        backend.currentTime = backend.duration
        backend.isPlaying = false
        model.pausePlayback()
        completion(generation, true)
        let deadline = ContinuousClock().now.advanced(by: .seconds(5))
        while model.playback?.completionHandlersInFlightForTesting ?? 0 > 0,
              ContinuousClock().now < deadline {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.playback?.completionHandlersInFlightForTesting, 0,
                       "the admitted decoder callback completes its model handoff")
        await model.waitForPlaybackOperationForTesting()
        try await settle(model, iterations: 100)

        XCTAssertFalse(model.isPlaying)
        XCTAssertFalse(backend.isPlaying)
        XCTAssertEqual(model.currentPodcastEpisodeID, ids[0].rawValue,
                       "a Pause admitted before the EOF callback keeps the finished item current")
        XCTAssertEqual(model.podcastQueueIDs, [ids[1].rawValue],
                       "the finished queue entry is removed without starting its successor")
        XCTAssertTrue(model.playback?.completed == true)
        let finished = try XCTUnwrap(model.episodes.first { $0.id == ids[0].rawValue })
        XCTAssertTrue(finished.isPlayed)
        XCTAssertNotNil(finished.retiredAt)
        let capturedStore = await storeCapture.store
        let store = try XCTUnwrap(capturedStore)
        let queue = try await store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [ids[1]])
        XCTAssertNil(model.playbackError)
        await model.close()
    }
}
