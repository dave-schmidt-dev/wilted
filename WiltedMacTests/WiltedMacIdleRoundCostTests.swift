import Foundation
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer
import XCTest
@testable import WiltedMac

/// An idle sync round (no library change since the last one) must not re-decode the library, and
/// its cost must not grow with the number of episodes (TASKS row 5).
@MainActor
final class WiltedMacIdleRoundCostTests: XCTestCase {
    private let flagOn = ["WILTED_LIBRARY_SYNC": "1"]
    private let feedURL = URL(string: "https://feeds.example.test/idle.xml")!
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    private func makeModel(_ directory: URL) -> WiltedMacModel {
        WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
    }

    private func bootstrapped(_ directory: URL) async throws -> (WiltedMacModel, LocalLibraryStore) {
        let model = makeModel(directory)
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return (model, try XCTUnwrap(model.store))
    }

    /// One feed with `count` episodes, the first two queued. Nothing is downloaded, so no media is offered.
    private func seed(_ store: LocalLibraryStore, count: Int) async throws -> [ItemID] {
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        try await store.save(feed: try PodcastFeed(itemID: feedID, canonicalURL: feedURL, title: "Show", createdAt: created))
        var ids: [ItemID] = []
        for index in 0..<count {
            let guid = "g\(index)"
            let enclosure = URL(string: "https://media.example.test/\(guid).mp3")!
            let id = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure)
            try await store.save(episode: try PodcastEpisode(
                itemID: id, feedID: feedID, feedURL: feedURL, rssGUID: guid, title: "Episode \(guid)",
                publishedTime: Timestamp(Date(timeIntervalSince1970: 1_700_000_000 + Double(index))),
                enclosureURL: enclosure, enclosureMediaType: "audio/mpeg", createdAt: created))
            ids.append(id)
        }
        if count >= 2 { try await store.replacePodcastQueue(try PodcastQueueState(episodeIDs: Array(ids.prefix(2)), currentEpisodeID: nil)) }
        return ids
    }

    /// Ends the sync runtime first, so the in-memory server (and its media directory) is released.
    private func finish(_ model: WiltedMacModel) async {
        model.stopLibrarySync()
        await model.waitForLibrarySyncShutdown()
        await model.close()
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for \(what)")
    }

    private func startSync(_ model: WiltedMacModel) -> WiltedMacLibrarySyncController? {
        let server = InMemoryLibraryServer(writerDeviceID: "mac-test")
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: flagOn, transport: InMemoryLibraryTransport(deviceID: "mac-test", server: server),
            debounce: .milliseconds(1), minimumInterval: .zero))
        return model.librarySyncController
    }

    /// The first round has run: the poller read, the publisher passed and any offer task ended.
    private func settleFirstRound(_ model: WiltedMacModel) async throws -> WiltedMacLibrarySyncController {
        let controller = try XCTUnwrap(model.librarySyncController)
        let poller = try XCTUnwrap(controller.inbound?.poller)
        try await eventually("the first sync round") {
            let cycles = await poller.cycleCount
            return cycles >= 1 && controller.passCount >= 1
        }
        await controller.waitForOfferReconcile()
        return controller
    }

    private func fullDecodeCost(_ store: LocalLibraryStore) async throws -> Int {
        let before = await store.podcastLibrarySnapshotFetchCount
        _ = try await store.podcastLibrarySnapshot(profile: .publication)
        return await store.podcastLibrarySnapshotFetchCount - before
    }

    // MARK: - Tests

    func testIdleRoundAfterTheFirstDecodesNothingAndSkipsStateOfferAndPositionWork() async throws {
        let directory = wiltedTemporaryDirectory("idle-round")
        let (model, store) = try await bootstrapped(directory)
        _ = try await seed(store, count: 40)
        _ = startSync(model)
        let controller = try await settleFirstRound(model)
        let poller = try XCTUnwrap(controller.inbound?.poller)
        let handoff = try XCTUnwrap(controller.handoff)
        // The publisher diffs against the baseline its first push acknowledged; that one catch-up
        // pass is not an idle round.
        await poller.pollNow()
        await controller.waitForOfferReconcile()

        let generation = store.changeGeneration
        let fetches = await store.podcastLibrarySnapshotFetchCount
        let decodes = await store.cachedPublicationDecodeCount
        let reconciles = controller.offerReconcileRuns
        let publishes = handoff.storedPositionPublishCount
        let passes = controller.passCount
        let contentBuilds = await controller.publisher.replicatedContentBuildCount
        let diffBuilds = await controller.publisher.stateDiffBuildCount

        await poller.pollNow()
        await controller.tickRound()
        await controller.tickRound()
        await controller.waitForOfferReconcile()

        XCTAssertGreaterThanOrEqual(controller.passCount, passes + 3, "the rounds really ran the publisher")
        XCTAssertEqual(store.changeGeneration, generation, "an idle round saves nothing to the library")
        let fetchesAfter = await store.podcastLibrarySnapshotFetchCount
        let decodesAfter = await store.cachedPublicationDecodeCount
        XCTAssertEqual(fetchesAfter, fetches, "no episode decode of any kind")
        XCTAssertEqual(decodesAfter, decodes)
        XCTAssertEqual(controller.offerReconcileRuns, reconciles, "the offer reconcile is skipped")
        XCTAssertEqual(handoff.storedPositionPublishCount, publishes, "an unchanged position list is not published")
        let contentBuildsAfter = await controller.publisher.replicatedContentBuildCount
        let diffBuildsAfter = await controller.publisher.stateDiffBuildCount
        XCTAssertEqual(contentBuildsAfter, contentBuilds, "the publisher rebuilds no state")
        XCTAssertEqual(diffBuildsAfter, diffBuilds)
        await finish(model)
    }

    func testALibraryChangeMakesTheNextRoundReadAndReconcileAgain() async throws {
        let (model, store) = try await bootstrapped(wiltedTemporaryDirectory("idle-round-change"))
        let ids = try await seed(store, count: 6)
        _ = startSync(model)
        let controller = try await settleFirstRound(model)
        let reconciles = controller.offerReconcileRuns
        let decodes = await store.cachedPublicationDecodeCount

        _ = try await store.retireEpisode(ids[5])
        await controller.tickRound()
        await controller.waitForOfferReconcile()

        let decodesAfter = await store.cachedPublicationDecodeCount
        XCTAssertEqual(decodesAfter, decodes + 1, "one decode serves the whole changed round")
        XCTAssertEqual(controller.offerReconcileRuns, reconciles + 1)
        await finish(model)
    }

    func testStateSourceRebuildsOnlyWhenTheStoreOrItsOtherInputsChange() async throws {
        let (model, store) = try await bootstrapped(wiltedTemporaryDirectory("idle-state-source"))
        let ids = try await seed(store, count: 5)
        let source = WiltedMacLocalLibraryStateSource(store: store, deviceID: "mac-test", playback: { nil }, reusesUnchangedState: true)

        let first = try await source.currentState()
        let second = try await source.currentState()
        XCTAssertEqual(source.buildCount, 1)
        XCTAssertEqual(first, second)

        _ = try await store.retireEpisode(ids[4])
        let third = try await source.currentState()
        XCTAssertEqual(source.buildCount, 2)
        XCTAssertNotEqual(third, second)
        let fresh = try await WiltedMacLocalLibraryStateSource(store: store, deviceID: "mac-test") { nil }.currentState()
        XCTAssertEqual(third, fresh, "the reused state equals one built from scratch")
        await finish(model)
    }

    func testPlaybackReadoutVariesWithoutRebuildingTheState() async throws {
        let (model, store) = try await bootstrapped(wiltedTemporaryDirectory("idle-state-playback"))
        let ids = try await seed(store, count: 3)
        let sample = LockedSample()
        let source = WiltedMacLocalLibraryStateSource(
            store: store, deviceID: "mac-test", playback: { sample.value }, reusesUnchangedState: true)

        let idle = try await source.currentState()
        XCTAssertNil(idle.currentPlayback)
        sample.value = WiltedMacPlaybackSample(
            episodeID: ids[0], positionSeconds: 12, rate: 1, isPlaying: true, revisionID: try RevisionID(rawValue: "rev-1"))
        let playing = try await source.currentState()
        XCTAssertEqual(playing.currentPlayback?.entryID, ids[0])
        XCTAssertEqual(playing.currentPlayback?.positionSeconds, 12)
        XCTAssertEqual(source.buildCount, 1, "a moving playhead is not a library change")
        await finish(model)
    }

    func testRelaunchOnALargeLibraryDecodesTheLibraryOnce() async throws {
        let directory = wiltedTemporaryDirectory("idle-relaunch")
        let (first, firstStore) = try await bootstrapped(directory)
        _ = try await seed(firstStore, count: 2_000)
        await first.close()

        let (model, store) = try await bootstrapped(directory)
        let oneDecode = try await fullDecodeCost(store)
        let fetchesBefore = await store.podcastLibrarySnapshotFetchCount
        let decodesBefore = await store.cachedPublicationDecodeCount
        _ = startSync(model)
        let controller = try await settleFirstRound(model)
        let poller = try XCTUnwrap(controller.inbound?.poller)
        for _ in 0..<3 { await poller.pollNow() }
        await controller.waitForOfferReconcile()

        let fetchesAfter = await store.podcastLibrarySnapshotFetchCount
        let decodesAfter = await store.cachedPublicationDecodeCount
        XCTAssertGreaterThan(oneDecode, 0)
        XCTAssertEqual(fetchesAfter - fetchesBefore, oneDecode, "start plus four rounds fetch the library exactly once")
        XCTAssertEqual(decodesAfter - decodesBefore, 1)
        await finish(model)
    }

    // MARK: - Profile (WILTED_IDLE_PROFILE=1)

    /// Writes the idle-round wall time at two library sizes to `.logs/idle-round-profile.txt`.
    /// Skipped unless asked for; run it in a Release build to read real costs.
    func testIdleRoundProfile() async throws {
        guard ProcessInfo.processInfo.environment["WILTED_IDLE_PROFILE"] == "1" else {
            throw XCTSkip("set WILTED_IDLE_PROFILE=1 to write the idle-round profile")
        }
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        var lines = ["configuration=\(configuration)"]
        for count in [200, 2_000] {
            let (model, store) = try await bootstrapped(wiltedTemporaryDirectory("idle-profile-\(count)"))
            _ = try await seed(store, count: count)
            let clock = ContinuousClock()
            let decode = try await clock.measure { _ = try await store.podcastLibrarySnapshot(profile: .publication) }
            _ = startSync(model)
            let controller = try await settleFirstRound(model)
            let poller = try XCTUnwrap(controller.inbound?.poller)
            let fetches = await store.podcastLibrarySnapshotFetchCount
            let rounds = 5
            let elapsed = await clock.measure {
                for _ in 0..<rounds { await poller.pollNow() }
            }
            await controller.waitForOfferReconcile()
            let fetchesAfter = await store.podcastLibrarySnapshotFetchCount
            lines.append("episodes=\(count) snapshotDecodeMs=\(Self.milliseconds(decode)) "
                + "idleRoundMs=\(Self.milliseconds(elapsed) / Double(rounds)) idleRoundDecodes=\(fetchesAfter - fetches)")
            await finish(model)
        }
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".logs", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(
            to: output.appendingPathComponent("idle-round-profile.txt"), atomically: true, encoding: .utf8)
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return (Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15).rounded()
    }
}

private final class LockedSample: @unchecked Sendable {
    private let lock = NSLock()
    private var sample: WiltedMacPlaybackSample?
    var value: WiltedMacPlaybackSample? {
        get { lock.withLock { sample } }
        set { lock.withLock { sample = newValue } }
    }
}
