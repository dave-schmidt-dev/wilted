import Foundation
import XCTest
import WiltedDomain
@testable import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacMorningReportReclaimTests: XCTestCase {
    private actor LoadHoldGate {
        private var entered = false
        private var released = false
        private var holdContinuation: CheckedContinuation<Void, Never>?

        func hold() async {
            entered = true
            guard !released else { return }
            await withCheckedContinuation { holdContinuation = $0 }
        }

        func waitUntilHeld(timeout: Duration = .seconds(5)) async -> Bool {
            if entered { return true }
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while !entered, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return entered
        }

        func release() {
            guard !released else { return }
            released = true
            let continuation = holdContinuation
            holdContinuation = nil
            continuation?.resume()
        }
    }

    private func makeFixture(_ name: String) async throws -> (
        model: WiltedMacModel,
        store: LocalLibraryStore,
        backend: WiltedMacScriptedBackend,
        controller: PlaybackController,
        directory: URL
    ) {
        let directory = wiltedTemporaryDirectory("report-reclaim-\(name)")
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: directory,
            storeBootstrap: { _ in store },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let backend = WiltedMacScriptedBackend()
        let controller = PlaybackController(store: store, backend: backend, deviceID: "fixture")
        model.playback = controller
        return (model, store, backend, controller, directory)
    }

    private func voiceRenderer() -> MorningReportBuilder.VoiceRenderer {
        { _, voiceID, outputURL in
            let sampleRate = 24_000
            let samples = (0..<(sampleRate * 2)).map {
                Float(0.25 * sin(2 * Double.pi * 330 * Double($0) / Double(sampleRate)))
            }
            let duration = try MorningReportAudio.write(samples: samples, sampleRate: sampleRate, to: outputURL)
            return ArticleNarrationAudio(
                audioURL: outputURL,
                duration: duration,
                voiceRevision: ArticleNarrationCoordinator.shortTextVoiceRevision(for: voiceID)
            )
        }
    }

    private func makeBuilder(
        model: WiltedMacModel,
        store: LocalLibraryStore,
        headline: String
    ) -> MorningReportBuilder {
        model.morningReport.makeBuilder(
            store: store,
            model: model,
            coordinates: WiltedCoordinates(latitude: 35.0, longitude: -80.0),
            renderVoice: voiceRenderer(),
            forecast: { _, _ in
                [MorningReportForecastPeriod(name: "Today", text: "Sunny with a high near 72.")]
            },
            headlines: { _, _ in
                MorningReportHeadlines(
                    hasNewsFeeds: true,
                    titles: [MorningReportStory(title: headline, sourceTitles: [])]
                )
            },
            calendar: Calendar(identifier: .gregorian)
        )
    }

    func testLoadedEarlierReportRefusesLeaseAndStaysUnretiredWithItsFile() async throws {
        let fixture = try await makeFixture("loaded")
        addTeardownBlock { await fixture.model.close() }
        let store = fixture.store
        let dayOne = Date(timeIntervalSince1970: 1_800_000_000)
        let dayTwo = Date(timeIntervalSince1970: 1_800_086_400)

        let firstOutcome = await makeBuilder(model: fixture.model, store: store, headline: "Day one story")
            .build(now: dayOne)
        guard case let .published(firstID, _, _, _, _) = firstOutcome else {
            return XCTFail("expected day one report to publish, got \(firstOutcome)")
        }
        let firstStored = try await store.readyRevision(for: firstID)
        let firstReady = try XCTUnwrap(firstStored)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstReady.mediaURL.path))

        // Load the earlier report into the player (without saving any playback position or making it queue-current).
        try await fixture.controller.load(revision: firstReady.revision, mediaURL: firstReady.mediaURL)
        XCTAssertEqual(fixture.controller.itemID, firstID)

        let secondOutcome = await makeBuilder(model: fixture.model, store: store, headline: "Day two story")
            .build(now: dayTwo)
        guard case let .published(secondID, _, _, _, retired) = secondOutcome else {
            return XCTFail("expected day two report to publish, got \(secondOutcome)")
        }

        XCTAssertEqual(retired, [], "a loaded report refuses the lease and is not retired")
        let books = try await store.audiobooks()
        XCTAssertEqual(books.first { $0.itemID == firstID }?.isRemoved, false)
        let firstRevisionAfter = try await store.readyRevision(for: firstID)
        XCTAssertNotNil(firstRevisionAfter)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstReady.mediaURL.path))
        let queue = try await store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [secondID, firstID])
    }

    func testLoadingEarlierReportRefusesLeaseAndStaysUnretiredWithItsFile() async throws {
        let fixture = try await makeFixture("loading")
        addTeardownBlock { await fixture.model.close() }
        let store = fixture.store
        let dayOne = Date(timeIntervalSince1970: 1_800_000_000)
        let dayTwo = Date(timeIntervalSince1970: 1_800_086_400)

        let firstOutcome = await makeBuilder(model: fixture.model, store: store, headline: "Loading day one")
            .build(now: dayOne)
        guard case let .published(firstID, _, _, _, _) = firstOutcome else {
            return XCTFail("expected day one report to publish, got \(firstOutcome)")
        }
        let firstStored = try await store.readyRevision(for: firstID)
        let firstReady = try XCTUnwrap(firstStored)

        let gate = LoadHoldGate()
        fixture.backend.beforeMediaOpenForTesting = { await gate.hold() }
        let loadTask = Task { @MainActor in
            try await fixture.controller.load(revision: firstReady.revision, mediaURL: firstReady.mediaURL)
        }
        let held = await gate.waitUntilHeld()
        XCTAssertTrue(held, "the load should pause before opening media")
        XCTAssertNil(fixture.controller.itemID, "the report is still loading, not yet loaded")

        let secondOutcome = await makeBuilder(model: fixture.model, store: store, headline: "Loading day two")
            .build(now: dayTwo)
        let fileKeptWhileLoading = FileManager.default.fileExists(atPath: firstReady.mediaURL.path)
        await gate.release()
        try await loadTask.value

        guard case let .published(secondID, _, _, _, retired) = secondOutcome else {
            return XCTFail("expected day two report to publish, got \(secondOutcome)")
        }
        XCTAssertEqual(retired, [], "an in-flight load refuses the lease and keeps the earlier report")
        XCTAssertTrue(fileKeptWhileLoading, "audio must survive while a load is in flight")
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstReady.mediaURL.path))
        let books = try await store.audiobooks()
        XCTAssertEqual(books.first { $0.itemID == firstID }?.isRemoved, false)
        let firstRevisionAfter = try await store.readyRevision(for: firstID)
        XCTAssertNotNil(firstRevisionAfter)
        let queue = try await store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [secondID, firstID])
    }

    func testIdleUnplayedEarlierReportIsLeasedRetiredReclaimedAndLeaseReleased() async throws {
        let fixture = try await makeFixture("idle-reclaim")
        addTeardownBlock { await fixture.model.close() }
        let store = fixture.store
        let dayOne = Date(timeIntervalSince1970: 1_800_000_000)
        let dayTwo = Date(timeIntervalSince1970: 1_800_086_400)

        let firstOutcome = await makeBuilder(model: fixture.model, store: store, headline: "Idle day one")
            .build(now: dayOne)
        guard case let .published(firstID, _, _, _, _) = firstOutcome else {
            return XCTFail("expected day one report to publish, got \(firstOutcome)")
        }
        let firstStored = try await store.readyRevision(for: firstID)
        let firstReady = try XCTUnwrap(firstStored)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstReady.mediaURL.path))

        let secondOutcome = await makeBuilder(model: fixture.model, store: store, headline: "Idle day two")
            .build(now: dayTwo)
        guard case let .published(secondID, _, _, _, retired) = secondOutcome else {
            return XCTFail("expected day two report to publish, got \(secondOutcome)")
        }
        let secondStored = try await store.readyRevision(for: secondID)
        let secondReady = try XCTUnwrap(secondStored)

        XCTAssertEqual(retired, [firstID])
        let books = try await store.audiobooks()
        XCTAssertEqual(books.first { $0.itemID == firstID }?.isRemoved, true)
        let firstRevisionAfter = try await store.readyRevision(for: firstID)
        XCTAssertNil(firstRevisionAfter)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstReady.mediaURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondReady.mediaURL.path))
        let queue = try await store.podcastQueueState()
        XCTAssertEqual(queue.episodeIDs, [secondID])

        // Lease must be released after reclaim, so the controller is not left holding any lease.
        try await fixture.controller.load(revision: secondReady.revision, mediaURL: secondReady.mediaURL)
        XCTAssertEqual(fixture.controller.itemID, secondID)
        let postLease = fixture.controller.leaseMediaForDeletion([firstID])
        XCTAssertNotNil(postLease)
        if let postLease { fixture.controller.release(postLease) }
    }
}
