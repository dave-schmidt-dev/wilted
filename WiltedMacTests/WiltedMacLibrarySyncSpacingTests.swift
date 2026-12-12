import Foundation
import CloudKit
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedMacLibrarySyncSpacingTests: XCTestCase {
    private let feedURL = URL(string: "https://feeds.example.test/spacing.xml")!
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    func testLibrarySyncPublicFailureProjectionUsesFixedCategoriesAndDropsPayloads() throws {
        let sentinel = "private-error-payload-sentinel"
        let cases: [(failure: Error, expected: String?)] = [
            (CKError(.requestRateLimited, userInfo: [NSLocalizedDescriptionKey: sentinel]), "category=cloudkit code=7"),
            (CloudKitSyncError.cloudKit(code: 2, message: sentinel), "category=mapped code=2"),
            (CloudKitSyncError.cloudKit(code: Int.max, message: sentinel), "category=mapped code=unknown"),
            (CloudKitSyncError.cloudKit(code: 20, message: sentinel), "category=mapped code=20"),
            (CloudKitSyncError.accountChanged, "category=ownerVerification"),
            (CloudKitSyncError.quarantined, "category=ownerVerification"),
            (CloudKitSyncError.serverRecordChanged, "category=cloudkit.conflict"),
            (CloudKitSyncError.stateCorrupt, "category=localState.corrupt"),
            (CloudKitSyncError.operationInProgress, "category=transport.inProgress"),
            (CloudKitSyncError.invalidRecordIdentity, "category=mapper.invalidRecordIdentity"),
            (CloudKitSyncError.invalidZone(sentinel), "category=mapper.invalidZone"),
            (CloudKitSyncError.unsupportedRecordType(sentinel), "category=mapper.unsupportedRecordType"),
            (CloudKitSyncError.missingField(sentinel), "category=mapper.missingField"),
            (CloudKitSyncError.invalidField(sentinel), "category=mapper.invalidField"),
            (CloudKitSyncError.assetUnavailable(sentinel), "category=media.assetUnavailable"),
            (CloudKitSyncError.assetCopyFailed(sentinel), "category=media.assetCopyFailed"),
            (CloudKitSyncError.cancelled, nil),
            (WiltedMacLibraryAccountError.notApproved, "category=ownerVerification.notApproved"),
            (LocalLibraryAccountBindingError.unhashedToken, "category=ownerVerification.binding"),
            (LocalLibraryAccountBindingError.invalidState(sentinel), "category=ownerVerification.binding"),
            (LocalLibraryAccountBindingError.corrupt, "category=ownerVerification.binding"),
            (TransportThrottled(retryAt: Date(timeIntervalSince1970: 0)), "category=transport.throttled"),
            (LibraryTransportError.staleStagedBatch, "category=transport.staleBatch"),
            (LibraryTransportError.superseded, "category=transport.superseded"),
            (LibraryTransportError.sendBlockedByConflicts(count: 7), "category=transport.conflicts"),
            (LibraryTransportError.notebookTombstoneResurrection, "category=transport.tombstone"),
            (LibraryTransportError.ownershipViolation(sentinel), "category=transport.ownership"),
            (LibraryTransportError.transport(sentinel), "category=transport.failure"),
            (LibraryRecordMapperError.invalidRecordName(sentinel), "category=mapper.invalidRecordName"),
            (LibraryRecordMapperError.wrongZone(sentinel), "category=mapper.wrongZone"),
            (LibraryRecordMapperError.missingPayload(sentinel), "category=mapper.missingPayload"),
            (LibraryRecordMapperError.payloadTooLarge(12), "category=mapper.payloadTooLarge"),
            (LibraryRecordMapperError.malformedPayload(recordName: sentinel, reason: sentinel), "category=mapper.malformedPayload"),
            (LibraryRecordMapperError.identityMismatch(sentinel), "category=mapper.identityMismatch"),
            (LibraryRecordMapperError.missingBaseEntry(sentinel), "category=mapper.missingBaseEntry"),
            (LibraryRecordMapperError.missingVersion, "category=mapper.missingVersion"),
            (LocalLibraryStoreError.invalidPodcastState(sentinel), "category=localStore.invalidState"),
            (LocalLibraryStoreError.immutableRevision(try RevisionID(rawValue: sentinel), site: .readyRevision),
             "category=localStore.immutableRevision"),
            (LocalLibraryStoreError.revisionBelongsToDifferentItem, "category=localStore.revisionMismatch"),
            (LocalLibraryStoreError.invalidPreparationStatus(sentinel), "category=localStore.invalidState"),
            (LocalLibraryStoreError.migrationPreflightFailed(sentinel), "category=localStore.migrationPreflight"),
            (LocalLibraryStoreError.invalidWorkTicketTransition(from: sentinel, to: sentinel),
             "category=localStore.workTicketTransition"),
            (LocalLibraryStoreError.invalidFeedAutomationPolicy(sentinel), "category=localStore.automationPolicy"),
            (LocalLibraryStoreError.incompatibleStoreVersion(sentinel), "category=localStore.incompatibleVersion"),
            (LocalLibraryStoreError.migrationRequired(fromVersion: 23), "category=localStore.migrationRequired"),
            (LocalLibraryStoreError.migrationFailedRestored(backupURL: URL(fileURLWithPath: "/\(sentinel)"), reason: sentinel),
             "category=localStore.migrationFailedRestored"),
            (LocalLibraryStoreError.migrationRestoreFailed(backupURL: URL(fileURLWithPath: "/\(sentinel)"), reason: sentinel),
             "category=localStore.migrationRestoreFailed"),
            (LocalLibraryStoreError.statisticsRebuildInProgress, "category=localStore.busy"),
            (DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: sentinel)), "category=coding.decode"),
            (EncodingError.invalidValue(sentinel, .init(codingPath: [], debugDescription: sentinel)), "category=coding.encode"),
            (CocoaError(.fileNoSuchFile), "category=cocoa.other"),
            (NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError), nil),
            (URLError(.cancelled), nil),
            (URLError(.timedOut), "category=url.timedOut"),
            (URLError(.cannotFindHost), "category=url.cannotFindHost"),
            (URLError(.cannotConnectToHost), "category=url.cannotConnectToHost"),
            (URLError(.networkConnectionLost, userInfo: [NSLocalizedDescriptionKey: sentinel]),
             "category=url.networkConnectionLost"),
            (URLError(.notConnectedToInternet), "category=url.notConnectedToInternet"),
            (URLError(.secureConnectionFailed), "category=url.secureConnectionFailed"),
            (URLError(.badURL), "category=url.other"),
            (CancellationError(), nil),
            (CKError(.operationCancelled), nil),
            (NSError(domain: sentinel, code: 999, userInfo: [NSLocalizedDescriptionKey: sentinel]), "category=other"),
        ]

        for (failure, expected) in cases {
            let output = WiltedMacLibrarySyncController.safePublishFailure(failure)
            XCTAssertEqual(output, expected)
            XCTAssertFalse(output?.contains(sentinel) ?? false, output ?? "cancellation is not logged")
        }
    }

    private func bootstrapped(_ name: String) async throws -> (WiltedMacModel, LocalLibraryStore) {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory(name),
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return (model, try XCTUnwrap(model.store))
    }

    private func seedEpisodes(_ store: LocalLibraryStore) async throws -> [ItemID] {
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        try await store.save(feed: try PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Show", createdAt: created
        ))
        var ids: [ItemID] = []
        for (index, guid) in ["a", "b"].enumerated() {
            let enclosure = URL(string: "https://media.example.test/\(guid).mp3")!
            let id = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure)
            try await store.save(episode: try PodcastEpisode(
                itemID: id, feedID: feedID, feedURL: feedURL, rssGUID: guid, title: "Episode \(guid)",
                publishedTime: Timestamp(Date(timeIntervalSince1970: 1_700_000_000 + Double(index))),
                enclosureURL: enclosure, enclosureMediaType: "audio/mpeg", createdAt: created
            ))
            ids.append(id)
        }
        return ids
    }

    private struct Rig {
        let server: InMemoryLibraryServer
        let transport: InMemoryLibraryTransport
        let sink: WiltedMacLibraryIntentSink
        let publisher: WiltedMacLibraryPublisher
    }

    private func rig(_ store: LocalLibraryStore) -> Rig {
        let server = InMemoryLibraryServer(writerDeviceID: "mac-test")
        let transport = InMemoryLibraryTransport(deviceID: "mac-test", server: server)
        let sink = WiltedMacLibraryIntentSink()
        let source = WiltedMacLocalLibraryStateSource(store: store, deviceID: "mac-test") { nil }
        let publisher = WiltedMacLibraryPublisher(source: source, transport: transport, sink: sink, isEnabled: true)
        return Rig(server: server, transport: transport, sink: sink, publisher: publisher)
    }

    /// Changes the queue in the store and in the observed model, as an edit does.
    private func setQueue(_ model: WiltedMacModel, _ store: LocalLibraryStore, _ id: ItemID) async throws {
        try await store.replacePodcastQueue(try PodcastQueueState(episodeIDs: [id]))
        model.podcastQueueIDs = [id.rawValue]
    }

    func testRunningPollerDefersTriggersUntilNextTickRound() async throws {
        let (model, store) = try await bootstrapped("sync-spacing-poller")
        let ids = try await seedEpisodes(store)
        let rig = rig(store)
        let inbound = WiltedMacInboundRuntime(
            source: WiltedMacLibraryReadyAudioSource(store: store), transport: rig.transport,
            directory: wiltedTemporaryDirectory("sync-spacing-poller-inbound"),
            deviceID: "mac-test", gate: TransportGate(), accountGate: WiltedMacLibraryAccountGate(open: true),
            preferences: WiltedMacLANPreferences(defaults: WiltedMacTestPreferences.ephemeral()),
            onDeviceRecords: { _ in }
        )
        let controller = WiltedMacLibrarySyncController(
            model: model, publisher: rig.publisher, sink: rig.sink, debounce: .zero, minimumInterval: .seconds(30)
        )
        controller.inbound = inbound
        // The poller's rounds publish nothing here, so tickRound() is driven explicitly.
        _ = inbound.start(sink: rig.sink, publishRound: {})
        await WiltedMacHeadless.eventually("launch trigger deferred") {
            controller.triggersDeferredToRound >= 1 && !controller.pendingTrigger
        }
        XCTAssertEqual(controller.passCount, 0, "the launch trigger leaves its pass to the first round")

        let changes = controller.observedChangeCount
        let deferred = controller.triggersDeferredToRound
        try await setQueue(model, store, ids[1])
        controller.requestPublish()
        controller.requestPublish()
        await WiltedMacHeadless.eventually("triggers deferred") {
            controller.observedChangeCount > changes && controller.triggersDeferredToRound > deferred
                && !controller.pendingTrigger
        }
        XCTAssertEqual(controller.passCount, 0, "N triggers must cause 0 passes while poller runs")

        await controller.tickRound()
        XCTAssertEqual(controller.passCount, 1, "tickRound publishes the latest state once")
        let queue = await rig.server.currentSnapshot.queue.map(\.entryID)
        XCTAssertEqual(queue, [ids[1]])

        await controller.close()
        await model.close()
    }

    func testWithoutPollerTriggersCoalesceAndRespectMinimumSpacing() async throws {
        let (model, store) = try await bootstrapped("sync-spacing-no-poller")
        let ids = try await seedEpisodes(store)
        let rig = rig(store)
        let clock = VirtualClock()
        let controller = WiltedMacLibrarySyncController(
            model: model, publisher: rig.publisher, sink: rig.sink,
            debounce: .zero, minimumInterval: .seconds(30),
            now: { clock.now }, sleep: { try await clock.sleep(for: $0) }
        )
        // With no previous pass, the launch trigger publishes at once.
        await WiltedMacHeadless.eventually("launch pass") { controller.passCount == 1 }
        XCTAssertEqual(clock.waiterCount, 0)

        // A burst 10 s later waits for the 30 s spacing: the loop parks until then.
        clock.advance(by: .seconds(10))
        let changes = controller.observedChangeCount
        try await setQueue(model, store, ids[1])
        controller.requestPublish()
        controller.requestPublish()
        await WiltedMacHeadless.eventually("burst parked on the spacing") {
            controller.observedChangeCount > changes && clock.waiterCount == 1
        }
        XCTAssertEqual(controller.passCount, 1, "no second pass inside 30 s")

        clock.advance(by: .seconds(19))
        XCTAssertEqual(clock.waiterCount, 1, "still inside 30 s at 29 s")
        XCTAssertEqual(controller.passCount, 1)

        clock.advance(by: .seconds(1))
        await WiltedMacHeadless.eventually("spaced pass") { controller.passCount == 2 && !controller.pendingTrigger }
        let queue = await rig.server.currentSnapshot.queue.map(\.entryID)
        XCTAssertEqual(queue, [ids[1]], "the burst coalesced into one pass with the latest state")
        XCTAssertEqual(clock.waiterCount, 0, "nothing else is waiting to publish")

        await controller.close()
        await model.close()
    }

    func testSyncNowRunsAtOnceEvenInsideSpacingWindow() async throws {
        let (model, store) = try await bootstrapped("sync-spacing-sync-now")
        let ids = try await seedEpisodes(store)
        let rig = rig(store)
        let clock = VirtualClock()
        let controller = WiltedMacLibrarySyncController(
            model: model, publisher: rig.publisher, sink: rig.sink,
            debounce: .zero, minimumInterval: .seconds(30),
            now: { clock.now }, sleep: { try await clock.sleep(for: $0) }
        )
        await WiltedMacHeadless.eventually("launch pass") { controller.passCount == 1 }

        clock.advance(by: .seconds(5))
        try await setQueue(model, store, ids[0])
        await controller.syncNow().value
        XCTAssertEqual(controller.passCount, 2, "syncNow runs at once regardless of 30 s spacing")
        let queue = await rig.server.currentSnapshot.queue.map(\.entryID)
        XCTAssertEqual(queue, [ids[0]])

        await controller.close()
        await model.close()
    }

    /// A launch with a poller makes one pass: the launch trigger is left to the first round,
    /// which runs at once and publishes.
    func testLaunchWithAPollerPublishesOnceInTheFirstRound() async throws {
        let (model, store) = try await bootstrapped("sync-spacing-launch")
        let ids = try await seedEpisodes(store)
        try await store.replacePodcastQueue(try PodcastQueueState(episodeIDs: [ids[0]]))
        let server = InMemoryLibraryServer(writerDeviceID: "mac-test")
        let transport = InMemoryLibraryTransport(deviceID: "mac-test", server: server)
        XCTAssertTrue(model.startLibrarySyncIfEnabled(
            environment: ["WILTED_LIBRARY_SYNC": "1"], transport: transport, debounce: .zero))
        let controller = try XCTUnwrap(model.librarySyncController)
        await WiltedMacHeadless.eventually("first round published") {
            controller.passCount == 1 && controller.triggersDeferredToRound >= 1 && !controller.pendingTrigger
        }
        let queue = await server.currentSnapshot.queue.map(\.entryID)
        XCTAssertEqual(queue, [ids[0]], "the first round publishes the launch state")
        XCTAssertEqual(controller.passCount, 1, "the launch trigger runs no pass of its own")

        model.stopLibrarySync()
        await model.waitForLibrarySyncShutdown()
        await model.close()
    }
}

private final class VirtualClock: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current: ContinuousClock.Instant = .now
    private var waiters: [Waiter] = []

    var now: ContinuousClock.Instant { lock.withLock { current } }
    /// Sleepers not yet due; a test waits for one before advancing, so no advance is missed.
    var waiterCount: Int { lock.withLock { waiters.count } }

    func sleep(for duration: Duration) async throws {
        guard duration > .zero else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldResumeNow: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    waiters.append(Waiter(id: id, deadline: current + duration, continuation: continuation))
                    return false
                }
                if shouldResumeNow {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due: [CheckedContinuation<Void, any Error>] = lock.withLock {
            current += duration
            var ready: [CheckedContinuation<Void, any Error>] = []
            waiters.removeAll { waiter in
                if waiter.deadline <= current {
                    ready.append(waiter.continuation)
                    return true
                }
                return false
            }
            return ready
        }
        for continuation in due {
            continuation.resume()
        }
    }
}
