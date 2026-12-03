import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// The Mac sends an automatic headline catalog change at most once every 15 minutes, in virtual
/// time. Owner actions and the first publish after launch skip the spacing.
private final class SpacingWorld: @unchecked Sendable {
    private let lock = NSLock()
    private var _now = Date(timeIntervalSince1970: 1_800_000_000)
    private var _revision: Int64 = 1
    private var _ownerCount: UInt64 = 0
    private var _publishes: [Int64] = []

    var now: Date { lock.withLock { _now } }
    var revision: Int64 { lock.withLock { _revision } }
    var ownerCount: UInt64 { lock.withLock { _ownerCount } }
    var publishedRevisions: [Int64] { lock.withLock { _publishes } }
    func advance(minutes: Double) { lock.withLock { _now = _now.addingTimeInterval(minutes * 60) } }
    func automaticChange() { lock.withLock { _revision += 1 } }
    func ownerChange() { lock.withLock { _revision += 1; _ownerCount += 1 } }
    func recordPublish(_ projection: LibraryHeadlineProjection) { lock.withLock { _publishes.append(projection.revision) } }
}

private struct RecordingHeadlineTransport: LibraryTransport {
    let inner: InMemoryLibraryTransport
    let world: SpacingWorld

    var supportsHeadlineProjection: Bool { true }
    func publishHeadlineProjection(_ projection: LibraryHeadlineProjection) async throws {
        world.recordPublish(projection)
    }
    func fetchHeadlineProjection() async throws -> LibraryHeadlineProjection? { nil }

    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        try await inner.fetchChanges(since: token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await inner.push(changes: changes) }
    func send(intent: LibraryIntent) async throws { try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        try await inner.publish(record, as: channel)
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await inner.fetchDeviceRecords() }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult { try await inner.poll(options) }
}

private struct EmptySource: LibraryStateSource {
    func currentState() async throws -> LibraryStateSnapshot { LibraryStateSnapshot() }
}

private struct QuietSink: LibraryIntentSink {
    func receive(_ intent: LibraryIntent) async throws {}
}

final class WiltedMacHeadlineCatalogSpacingTests: XCTestCase {
    private func publisher(_ world: SpacingWorld) -> WiltedMacLibraryPublisher {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let transport = RecordingHeadlineTransport(
            inner: InMemoryLibraryTransport(deviceID: "mac", server: server), world: world)
        return WiltedMacLibraryPublisher(
            source: EmptySource(), transport: transport, sink: QuietSink(), isEnabled: true,
            relaysIntents: false, clock: { world.now },
            headlineProjectionProvider: {
                try? LibraryHeadlineProjection(
                    revision: world.revision, updatedAt: world.now, recent: [], saved: [], publishers: [])
            },
            headlinePublishNowProvider: { world.ownerCount })
    }

    /// Runs one 30 s round per call.
    private func rounds(_ count: Int, _ pub: WiltedMacLibraryPublisher, _ world: SpacingWorld) async throws {
        for _ in 0..<count {
            _ = try await pub.sync()
            world.advance(minutes: 0.5)
        }
    }

    func testSpacingConstantIsFifteenMinutes() {
        XCTAssertEqual(WiltedMacLibraryPublisher.headlineCatalogMinimumSpacing, 15 * 60)
    }

    func testAutomaticChangesWaitFifteenMinutesAndGoOutTogether() async throws {
        let world = SpacingWorld()
        let pub = publisher(world)
        _ = try await pub.sync()
        XCTAssertEqual(world.publishedRevisions, [1], "the first publish after launch is not delayed")

        // 14 virtual minutes: a change every 2 minutes, a sync round every 30 s.
        for minute in 0..<14 {
            if minute % 2 == 0 { world.automaticChange() }
            try await rounds(2, pub, world)
        }
        XCTAssertEqual(world.publishedRevisions, [1], "no further send inside the spacing")

        let carried = world.revision
        try await rounds(1, pub, world) // minute 14
        try await rounds(2, pub, world) // minute 15 and a half
        XCTAssertEqual(world.publishedRevisions, [1, carried], "one send carries every waiting change")
        try await rounds(10, pub, world)
        XCTAssertEqual(world.publishedRevisions.count, 2, "nothing more to send")
    }

    func testOwnerActionPublishesAtTheNextPassOneMinuteAfterTheLastPublish() async throws {
        let world = SpacingWorld()
        let pub = publisher(world)
        _ = try await pub.sync()
        world.advance(minutes: 1)
        world.ownerChange()
        _ = try await pub.sync()
        XCTAssertEqual(world.publishedRevisions, [1, 2])

        world.advance(minutes: 1)
        world.automaticChange()
        _ = try await pub.sync()
        XCTAssertEqual(world.publishedRevisions, [1, 2], "an automatic change after an owner send waits again")
    }

    func testOwnerActionDuringTheWaitCarriesTheWaitingAutomaticChanges() async throws {
        let world = SpacingWorld()
        let pub = publisher(world)
        _ = try await pub.sync()
        world.advance(minutes: 2)
        world.automaticChange()
        _ = try await pub.sync()
        world.advance(minutes: 2)
        world.ownerChange()
        _ = try await pub.sync()
        XCTAssertEqual(world.publishedRevisions, [1, 3])
    }

    @MainActor
    func testPhoneSaveCommandAppliedOnTheMacMarksTheCatalogPublishNow() async throws {
        let story = try LibraryHeadlineStory(
            id: "story-a", title: "A story", publisherID: "feed-a", publisherName: "Example News",
            link: URL(string: "https://example.com/story-a"), publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            firstSeenAt: Date(timeIntervalSince1970: 1_800_000_000), lastSeenAt: Date(timeIntervalSince1970: 1_800_000_000))
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let directory = wiltedTemporaryDirectory("headline-spacing-applier")
        let store = WiltedMacHeadlineCatalogStore(
            fileURL: directory.appendingPathComponent("catalog.json"), now: { at })
        _ = try store.mergeRecent([story], at: at)
        let intent = try LibraryIntent.setHeadlineSaved(
            story: story, isSaved: true, basedOnRevision: 0, deviceID: "iphone", createdAt: at, id: "save-a")
        var marks = 0
        let applier = WiltedMacIntentApplier(
            host: FakeDecisionHost(),
            ledger: WiltedMacIntentLedger(fileURL: directory.appendingPathComponent("ledger.json"), now: { at }),
            book: WiltedMacIntentOutcomeBook(fileURL: nil, now: { at }),
            transport: InMemoryLibraryTransport(
                deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac")),
            headlineCatalog: store, now: { at },
            onHeadlineCommandApplied: { marks += 1 })
        try await applier.apply(intent)
        XCTAssertEqual(marks, 1)
    }

    @MainActor
    func testOnlyOwnerActionsMarkTheCatalogPublishNow() async throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("headline-spacing-model"),
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let state = model.headlineCatalogState
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        state.refresh(at: now)
        _ = state.reconcileFilteredStories(at: now.addingTimeInterval(3_600))
        _ = state.projectionForPublication(at: now.addingTimeInterval(7_200))
        XCTAssertEqual(state.publishNowCount, 0, "automatic work never marks publish-now")
        state.markPublishNow()
        XCTAssertEqual(state.publishNowCount, 1)
    }
}
