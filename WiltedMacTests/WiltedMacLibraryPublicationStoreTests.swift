import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import WiltedProducer
import XCTest
@testable import WiltedMac

actor PublicationBytes {
    var bytes: [String: Data] = [:]
    var writes = 0
    var failingWrite: Int?
    var hook: (@Sendable (Int) async -> Void)?
    func load(_ key: String) -> Data? { bytes[key] }
    func seed(owner: String, data: Data) { bytes[WiltedMacLibraryPublicationStore.key(for: owner)] = data }
    func seedRaw(_ key: String, _ data: Data) { bytes[key] = data }
    /// Fails every saved-baseline write while true (the publication envelope is unaffected).
    var failsBaselineWrites = false
    var baselineWrites = 0
    func failBaselineWrites(_ value: Bool) { failsBaselineWrites = value }
    func fail(_ number: Int?) { failingWrite = number }
    func setHook(_ value: (@Sendable (Int) async -> Void)?) { hook = value }
    /// `writes`, the hook and injected failures count publication envelope writes only; the saved
    /// baseline (`library-author-baseline:`) is stored without being numbered.
    func save(_ key: String, _ value: Data) async throws {
        if key.hasPrefix("library-author-baseline:") {
            if failsBaselineWrites { throw LibraryTransportError.transport("injected baseline write failure") }
            baselineWrites += 1
            bytes[key] = value
            return
        }
        writes += 1
        await hook?(writes)
        if writes == failingWrite { throw LibraryTransportError.transport("injected sidecar write failure") }
        bytes[key] = value
    }
    nonisolated var store: WiltedMacLibraryPublicationStore {
        .init(loadBytes: { await self.load($0) }, saveBytes: { try await self.save($0, $1) })
    }
}

actor PublicationBarrier {
    private var arrived = false
    private var released = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        arrived = true; arrivals.forEach { $0.resume() }; arrivals = []
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func wait() async { if !arrived { await withCheckedContinuation { arrivals.append($0) } } }
    func release() { released = true; waiters.forEach { $0.resume() }; waiters = [] }
}

actor PublicationOwnerBox {
    var value: String? = "owner"
    func set(_ value: String?) { self.value = value }
}

actor PublicationSource: LibraryStateSource {
    var value: LibraryStateSnapshot
    var hook: (@Sendable () async -> Void)?
    init(_ value: LibraryStateSnapshot) { self.value = value }
    func set(_ value: LibraryStateSnapshot) { self.value = value }
    func setHook(_ value: (@Sendable () async -> Void)?) { hook = value }
    func currentState() async throws -> LibraryStateSnapshot {
        let captured = value
        await hook?()
        return captured
    }
}

struct PublicationSink: LibraryIntentSink { func receive(_ intent: LibraryIntent) async throws {} }

actor PublicationTransport: LibraryTransport {
    enum Failure: Equatable { case missing, conflict, retryable, terminal, deletion, unrelated }
    let inner: InMemoryLibraryTransport
    var failure: Failure?
    var tokenFails = false
    var receiptFails = false
    var tokenHook: (@Sendable () async -> Void)?
    var pushes = 0
    var receipts: [LibraryPublication] = []
    /// Every `since` position asked for, in order; nil is a fetch of the zone's whole history.
    var fetchedSince: [LibraryChangeToken?] = []
    /// Simulates a server reset: the fetch starts over from nil and says it is a full bootstrap.
    var serverReset = false
    /// Simulates an engine that cannot decode a saved position.
    var rejectsSavedPosition = false
    init(_ inner: InMemoryLibraryTransport) { self.inner = inner }
    func resetServer(_ value: Bool) { serverReset = value }
    func rejectSavedPosition(_ value: Bool) { rejectsSavedPosition = value }
    /// Pairs the poller knows; `trackedPairs` lists each restore the publisher made.
    var pairs: Set<LibraryPlaybackPair> = []
    var trackedPairs: [Set<LibraryPlaybackPair>] = []
    func learn(_ pair: LibraryPlaybackPair) { pairs.insert(pair) }
    func track(pairs restored: Set<LibraryPlaybackPair>) { trackedPairs.append(restored); pairs.formUnion(restored) }
    func knownPlaybackPairs() -> Set<LibraryPlaybackPair> { pairs }
    func setFailure(_ value: Failure?) { failure = value }
    func failToken(_ value: Bool) { tokenFails = value }
    func failReceipt(_ value: Bool) { receiptFails = value }
    func setTokenHook(_ value: (@Sendable () async -> Void)?) { tokenHook = value }
    func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        fetchedSince.append(token)
        if rejectsSavedPosition, token != nil { throw CloudKitSyncError.stateCorrupt }
        let batch = try await inner.fetchChanges(since: serverReset ? nil : token)
        guard serverReset else { return batch }
        return LibraryChangeBatch(generationID: batch.generationID, changes: batch.changes, token: batch.token,
            provenance: .init(ownerToken: "owner", operationGeneration: 0, isFullBootstrap: true),
            observedPublication: batch.observedPublication)
    }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await inner.commitFetchedState(token) }
    func commitSentState(_ token: LibraryChangeToken?) async throws {
        await tokenHook?()
        if tokenFails { throw LibraryTransportError.transport("injected token failure") }
        try await inner.commitSentState(token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult {
        pushes += 1
        let result = try await inner.push(changes: changes)
        guard let failure, let rejected = changes.first(where: { failure != .deletion || $0.key.kind == .slot }) else { return result }
        if failure == .unrelated {
            return LibraryPushResult(token: result.token, acknowledged: result.acknowledged,
                failures: [.init(key: .init(kind: .entry, id: try ItemID(rawValue: "unrelated")), disposition: .terminal)])
        }
        let accepted = result.acknowledged.filter { $0.key != rejected.key }
        let disposition: LibraryFailureDisposition?
        switch failure {
        case .missing, .deletion: disposition = nil
        case .conflict: disposition = .conflict
        case .retryable: disposition = .retryable
        case .terminal, .unrelated: disposition = .terminal
        }
        let failures = disposition.map { [LibraryPushFailure(key: rejected.key, disposition: $0)] } ?? []
        return LibraryPushResult(token: result.token, acknowledged: accepted, failures: failures)
    }
    func publishPublication(_ value: LibraryPublication) async throws {
        receipts.append(value)
        if receiptFails { throw LibraryTransportError.transport("injected receipt failure") }
        try await inner.publishPublication(value)
    }
    func readPublication() async throws -> LibraryPublication? { try await inner.readPublication() }
    func send(intent: LibraryIntent) async throws { try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { [] }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {}
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { .init() }
}

struct PublicationScenario: Sendable {
    let bytes = PublicationBytes()
    let server = InMemoryLibraryServer(writerDeviceID: "mac")
    let source: PublicationSource
    let inner: InMemoryLibraryTransport
    let transport: PublicationTransport
    init() throws {
        source = PublicationSource(try Self.state())
        inner = InMemoryLibraryTransport(deviceID: "mac", server: server)
        transport = PublicationTransport(inner)
    }
    static func state(title: String = "Captured", queued: Bool = true) throws -> LibraryStateSnapshot {
        let feed = try ItemID(rawValue: "feed-publication")
        let entry = try ItemID(rawValue: "entry-publication")
        return LibraryStateSnapshot(feeds: [LibrarySource(id: feed, kind: .podcastFeed, title: "Feed")],
            episodes: [try LibraryEntry(id: entry, kind: .podcastEpisode, sourceID: feed, title: title,
                                       summary: "", publishedAt: Date(timeIntervalSince1970: 1))],
            queue: queued ? [entry] : [])
    }
    func publisher(owner: String = "owner", date: Date = Date(timeIntervalSince1970: 100),
                   ownerProvider: (@Sendable () async -> String?)? = nil) -> WiltedMacLibraryPublisher {
        WiltedMacLibraryPublisher(source: source, transport: transport, sink: PublicationSink(), relaysIntents: false,
            clock: { date }, publicationStore: bytes.store, deviceID: "mac", approvedOwner: ownerProvider ?? { owner })
    }
    /// A relaunch: a new transport and publisher over the same server (or `server`) and saved bytes.
    func relaunch(owner: String = "owner", server: InMemoryLibraryServer? = nil)
        -> (transport: PublicationTransport, publisher: WiltedMacLibraryPublisher) {
        let transport = PublicationTransport(InMemoryLibraryTransport(deviceID: "mac", server: server ?? self.server))
        let publisher = WiltedMacLibraryPublisher(source: source, transport: transport, sink: PublicationSink(),
            relaysIntents: false, clock: { Date(timeIntervalSince1970: 100) }, publicationStore: bytes.store,
            deviceID: "mac", approvedOwner: { owner })
        return (transport, publisher)
    }
}

@MainActor
final class WiltedMacLibraryPublicationStoreTests: XCTestCase {
    private func pending() throws -> WiltedMacLibraryPublicationEnvelope {
        let change = LibraryChange.source(LibrarySource(id: try ItemID(rawValue: "feed-sidecar"), kind: .podcastFeed, title: "Feed"))
        return .init(ownerToken: "owner", pending: .init(id: "operation", writerDeviceID: "mac", captured: [change], remaining: [change]))
    }
    private func receipt() throws -> LibraryPublication { try .init(id: "operation", publishedAt: Date(timeIntervalSince1970: 42), writerDeviceID: "mac") }

    func testAbsentSidecarHasUnknownDateAndNoPendingObligation() async throws {
        let value = try await PublicationBytes().store.load(owner: "owner")
        XCTAssertNil(value.fulfilled); XCTAssertNil(value.pending)
    }
    func testPendingOperationRoundTripsWithoutInventingPublicationDate() async throws {
        let bytes = PublicationBytes(); let original = try pending()
        try await bytes.store.save(original)
        let loaded = try await bytes.store.load(owner: "owner")
        XCTAssertEqual(loaded, original); XCTAssertNil(loaded.pending?.publishedAt)
    }
    func testFulfilledEvidenceRoundTripsItsOriginalIdentityAndDate() async throws {
        let bytes = PublicationBytes(); let value = try receipt()
        try await bytes.store.save(.init(ownerToken: "owner", fulfilled: value))
        let loaded = try await bytes.store.load(owner: "owner")
        XCTAssertEqual(loaded.fulfilled, value)
    }
    func testDifferentOwnerRetainsHistoricalBytesWithoutPresentingThem() async throws {
        let bytes = PublicationBytes(); let value = try receipt()
        try await bytes.store.save(.init(ownerToken: "owner", fulfilled: value))
        let other = try await bytes.store.load(owner: "other")
        let historical = try await bytes.store.load(owner: "owner")
        XCTAssertNil(other.fulfilled); XCTAssertEqual(historical.fulfilled, value)
    }
    func testDamagedSidecarIsAnErrorRatherThanNow() async {
        let bytes = PublicationBytes(); await bytes.seed(owner: "owner", data: Data("damaged".utf8))
        do { _ = try await bytes.store.load(owner: "owner"); XCTFail("damaged evidence accepted") } catch {}
    }
    func testForgedAccountAssociationIsRejected() async throws {
        let bytes = PublicationBytes(); var value = try pending(); value.ownerToken = "other"
        await bytes.seed(owner: "owner", data: try JSONEncoder().encode(value))
        do { _ = try await bytes.store.load(owner: "owner"); XCTFail("wrong account accepted") } catch {}
    }
    func testDuplicateRemainingKeysAreRejectedAsDamagedEvidence() async throws {
        let bytes = PublicationBytes(); var value = try pending()
        let duplicate = value.pending!.remaining[0]
        value.pending?.remaining.append(duplicate)
        await bytes.seed(owner: "owner", data: try JSONEncoder().encode(value))
        do { _ = try await bytes.store.load(owner: "owner"); XCTFail("duplicate obligation accepted") } catch {}
    }
    func testChangedRemainingPayloadUnderCapturedKeyIsRejected() async throws {
        let bytes = PublicationBytes(); var value = try pending()
        value.pending?.remaining = [.source(LibrarySource(id: try ItemID(rawValue: "feed-sidecar"), kind: .podcastFeed, title: "Forged"))]
        await bytes.seed(owner: "owner", data: try JSONEncoder().encode(value))
        do { _ = try await bytes.store.load(owner: "owner"); XCTFail("changed captured value accepted") } catch {}
    }
    func testEmptyUnfulfilledObligationIsRejectedInsteadOfStallingForever() async throws {
        let bytes = PublicationBytes(); var value = try pending(); value.pending?.remaining = []
        await bytes.seed(owner: "owner", data: try JSONEncoder().encode(value))
        do { _ = try await bytes.store.load(owner: "owner"); XCTFail("impossible retry state accepted") } catch {}
    }
    func testFailedSaveKeepsPriorDurableEvidence() async throws {
        let bytes = PublicationBytes(); let old = try receipt()
        try await bytes.store.save(.init(ownerToken: "owner", fulfilled: old)); await bytes.fail(2)
        do { try await bytes.store.save(pending()); XCTFail("failure hidden") } catch {}
        let loaded = try await bytes.store.load(owner: "owner")
        XCTAssertEqual(loaded.fulfilled, old); XCTAssertNil(loaded.pending)
    }
    func testExistingProducerSQLiteSidecarHydratesAcrossHelperReopen() async throws {
        let root = wiltedTemporaryDirectory("publication-sidecar-sqlite")
        let local = try LocalLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        let value = try receipt()
        try await WiltedMacLibraryPublicationStore.store(local).save(.init(ownerToken: "owner", fulfilled: value))
        let reopened = WiltedMacLibraryPublicationStore.store(local)
        let loaded = try await reopened.load(owner: "owner")
        let raw = try await local.syncState(for: WiltedMacLibraryPublicationStore.key(for: "owner"))
        XCTAssertEqual(loaded.fulfilled, value); XCTAssertFalse(try XCTUnwrap(raw).engineState.isEmpty)
    }

    // MARK: Saved fetch position across launches

    func testRelaunchResumesFromSavedPositionInsteadOfRefetchingWholeHistory() async throws {
        let scenario = try PublicationScenario()
        _ = try await scenario.publisher().sync(includesStats: false)
        let first = await scenario.transport.fetchedSince
        XCTAssertEqual(first, [nil], "the very first launch seeds from the whole zone")
        let firstPushes = await scenario.transport.pushes
        XCTAssertEqual(firstPushes, 1)
        let savedPosition = await scenario.inner.committedFetchToken

        let next = scenario.relaunch()
        _ = try await next.publisher.sync(includesStats: false)
        let resumed = await next.transport.fetchedSince
        XCTAssertEqual(resumed.count, 1)
        XCTAssertNotNil(resumed.first ?? nil, "a relaunch must resume from the saved position, not from nil")
        XCTAssertEqual(resumed.first ?? nil, savedPosition)
        let resumedPushes = await next.transport.pushes
        XCTAssertEqual(resumedPushes, 0, "the resumed baseline already matches the server")
    }

    func testResumedBaselineStillPublishesOnlyWhatChanged() async throws {
        let scenario = try PublicationScenario()
        _ = try await scenario.publisher().sync(includesStats: false)
        await scenario.source.set(try PublicationScenario.state(title: "Renamed"))
        let next = scenario.relaunch()
        let report = try await next.publisher.sync(includesStats: false)
        XCTAssertEqual(report.pushed, 1)
        let entry = try ItemID(rawValue: "entry-publication")
        let snapshot = await scenario.server.currentSnapshot
        XCTAssertEqual(snapshot.entries[entry]?.title, "Renamed")
        XCTAssertNotNil(snapshot.slots[entry])
    }

    func testSavedBaselineIncludesAcknowledgedPushesWhenTheDeltaDoesNotEchoThem() async throws {
        let scenario = try PublicationScenario()
        _ = try await scenario.publisher().sync(includesStats: false)
        // A server whose log holds nothing after the saved position: no echo of this Mac's own writes.
        let next = scenario.relaunch(server: InMemoryLibraryServer(writerDeviceID: "mac"))
        _ = try await next.publisher.sync(includesStats: false)
        let fetched = await next.transport.fetchedSince
        XCTAssertNotNil(fetched.first ?? nil)
        let pushes = await next.transport.pushes
        XCTAssertEqual(pushes, 0, "the pushed content was saved with the baseline")
    }

    func testAnotherAccountNeverResumesFromThisAccountsPosition() async throws {
        let scenario = try PublicationScenario()
        _ = try await scenario.publisher().sync(includesStats: false)
        let other = scenario.relaunch(owner: "other")
        _ = try await other.publisher.sync(includesStats: false)
        let fetched = await other.transport.fetchedSince
        XCTAssertEqual(fetched, [nil])
    }

    func testFullBootstrapAfterServerResetReplacesSavedBaseline() async throws {
        let scenario = try PublicationScenario()
        _ = try await scenario.publisher().sync(includesStats: false)
        let wiped = InMemoryLibraryServer(writerDeviceID: "mac")
        let next = scenario.relaunch(server: wiped)
        await next.transport.resetServer(true)
        _ = try await next.publisher.sync(includesStats: false)
        let wipedPushes = await next.transport.pushes
        XCTAssertEqual(wipedPushes, 1, "a wiped zone is republished, not trusted from the saved copy")
        let entry = try ItemID(rawValue: "entry-publication")
        let restored = await wiped.currentSnapshot.entries[entry]
        XCTAssertNotNil(restored)
    }

    func testRejectedSavedPositionFallsBackToOneFullSeed() async throws {
        let scenario = try PublicationScenario()
        _ = try await scenario.publisher().sync(includesStats: false)
        let next = scenario.relaunch()
        await next.transport.rejectSavedPosition(true)
        _ = try await next.publisher.sync(includesStats: false)
        let fetched = await next.transport.fetchedSince
        XCTAssertEqual(fetched.count, 2)
        XCTAssertNotNil(fetched.first ?? nil)
        XCTAssertNil(fetched.last ?? nil)
        let pushes = await next.transport.pushes
        XCTAssertEqual(pushes, 0)
    }

    func testDamagedSavedPositionFallsBackToOneFullSeed() async throws {
        let scenario = try PublicationScenario()
        await scenario.bytes.seedRaw(WiltedMacLibraryPublicationStore.baselineKey(for: "owner"), Data("damaged".utf8))
        _ = try await scenario.publisher().sync(includesStats: false)
        let fetched = await scenario.transport.fetchedSince
        XCTAssertEqual(fetched, [nil])
    }

    // MARK: Known playback pairs and failed saves across launches

    private static func phonePair() throws -> LibraryPlaybackPair {
        LibraryPlaybackPair(deviceID: "phone", entryID: try ItemID(rawValue: "entry-publication"))
    }

    func testRelaunchRestoresThePlaybackPairsTheLastLaunchKnew() async throws {
        let scenario = try PublicationScenario()
        await scenario.transport.learn(try Self.phonePair())
        _ = try await scenario.publisher().sync(includesStats: false)
        let next = scenario.relaunch()
        _ = try await next.publisher.sync(includesStats: false)
        let restored = await next.transport.trackedPairs
        XCTAssertEqual(restored, [[try Self.phonePair()]], "the poller must read the phone's progress without a now-playing hint")
    }

    func testPairsAreNotRestoredForAnotherAccountAServerResetOrARejectedPosition() async throws {
        let scenario = try PublicationScenario()
        await scenario.transport.learn(try Self.phonePair())
        _ = try await scenario.publisher().sync(includesStats: false)
        let other = scenario.relaunch(owner: "other")
        _ = try await other.publisher.sync(includesStats: false)
        let wiped = scenario.relaunch(server: InMemoryLibraryServer(writerDeviceID: "mac"))
        await wiped.transport.resetServer(true)
        _ = try await wiped.publisher.sync(includesStats: false)
        let rejected = scenario.relaunch()
        await rejected.transport.rejectSavedPosition(true)
        _ = try await rejected.publisher.sync(includesStats: false)
        for transport in [other.transport, wiped.transport, rejected.transport] {
            let restored = await transport.trackedPairs
            XCTAssertEqual(restored, [])
        }
    }

    func testFailedBaselineSaveKeepsThePriorBaselineAndPositionAcrossReopen() async throws {
        let scenario = try PublicationScenario()
        _ = try await scenario.publisher().sync(includesStats: false)
        let savedPosition = await scenario.inner.committedFetchToken
        let key = WiltedMacLibraryPublicationStore.baselineKey(for: "owner")
        let savedBytes = await scenario.bytes.load(key)

        await scenario.bytes.failBaselineWrites(true)
        await scenario.source.set(try PublicationScenario.state(title: "Renamed"))
        let failing = scenario.relaunch()
        let report = try await failing.publisher.sync(includesStats: false)
        XCTAssertEqual(report.pushed, 1, "a failed baseline save never blocks publishing")
        let afterFailure = await scenario.bytes.load(key)
        XCTAssertEqual(afterFailure, savedBytes, "the earlier baseline and its position stay in force")

        await scenario.bytes.failBaselineWrites(false)
        let reopened = scenario.relaunch()
        _ = try await reopened.publisher.sync(includesStats: false)
        let fetched = await reopened.transport.fetchedSince
        XCTAssertEqual(fetched, [savedPosition], "the reopen resumes from the last saved position, never one ahead of it")
        let pushes = await reopened.transport.pushes
        XCTAssertEqual(pushes, 0, "the changes since that position include the push made while saves failed")
        let entry = try ItemID(rawValue: "entry-publication")
        let title = await scenario.server.currentSnapshot.entries[entry]?.title
        XCTAssertEqual(title, "Renamed")
    }

    func testPairLearnedMidSessionIsSavedWithoutAPushAndAnIdlePassWritesNothing() async throws {
        let scenario = try PublicationScenario()
        let publisher = scenario.publisher()
        _ = try await publisher.sync(includesStats: false)
        await scenario.transport.learn(try Self.phonePair())  // a now-playing hint, no library change
        _ = try await publisher.sync(includesStats: false)
        let afterLearning = await scenario.bytes.baselineWrites
        _ = try await publisher.sync(includesStats: false)
        _ = try await publisher.sync(includesStats: false)
        let afterIdle = await scenario.bytes.baselineWrites
        XCTAssertEqual(afterIdle, afterLearning, "idle passes write nothing")
        let pushes = await scenario.transport.pushes
        XCTAssertEqual(pushes, 1)
        let next = scenario.relaunch()
        _ = try await next.publisher.sync(includesStats: false)
        let restored = await next.transport.trackedPairs
        XCTAssertEqual(restored, [[try Self.phonePair()]])
    }

    func testOnlyPairsForLibraryEntriesAreSaved() async throws {
        let scenario = try PublicationScenario()
        let stray = LibraryPlaybackPair(deviceID: "phone", entryID: try ItemID(rawValue: "not-in-library"))
        await scenario.transport.learn(try Self.phonePair())
        await scenario.transport.learn(stray)
        _ = try await scenario.publisher().sync(includesStats: false)
        let next = scenario.relaunch()
        _ = try await next.publisher.sync(includesStats: false)
        let restored = await next.transport.trackedPairs
        XCTAssertEqual(restored, [[try Self.phonePair()]])
    }
}
