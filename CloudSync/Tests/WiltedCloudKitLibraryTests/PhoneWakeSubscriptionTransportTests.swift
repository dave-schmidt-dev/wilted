import CloudKit
import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// The transport's wake-subscription check: owner-gated, clearance-checked, outside the serial gate,
/// timed out, single flight and run once after success; only counts reach the log and archive.
final class PhoneWakeSubscriptionTransportTests: XCTestCase {
    private actor RecordingSubscriptionStore: CloudKitSubscriptionStore {
        private(set) var subscriptions: [CKSubscription]
        private(set) var requests: [String] = []
        private var onList: (@Sendable () async -> Void)?

        init(_ subscriptions: [CKSubscription] = []) {
            self.subscriptions = subscriptions
        }

        func setOnList(_ action: @escaping @Sendable () async -> Void) { onList = action }

        func allSubscriptions() async throws -> [CKSubscription] {
            requests.append("list")
            if let onList { await onList() }
            return subscriptions
        }

        func save(_ subscription: CKSubscription) async throws {
            requests.append("save")
            subscriptions.removeAll { $0.subscriptionID == subscription.subscriptionID }
            subscriptions.append(subscription)
        }

        func delete(ids: [CKSubscription.ID]) async throws {
            requests.append("delete")
            subscriptions.removeAll { ids.contains($0.subscriptionID) }
        }
    }

    private actor HangingSubscriptionStore: CloudKitSubscriptionStore {
        private(set) var requests: [String] = []
        private var entered = false
        private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func waitUntilRequestEntered() async {
            if entered { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                enteredWaiters.append(continuation)
            }
        }

        func release() {
            let waiters = releaseWaiters
            releaseWaiters = []
            for waiter in waiters { waiter.resume() }
        }

        func allSubscriptions() async throws -> [CKSubscription] {
            requests.append("list")
            return []
        }

        func save(_ subscription: CKSubscription) async throws {
            requests.append("save")
            if !entered {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters = []
                for waiter in waiters { waiter.resume() }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                releaseWaiters.append(continuation)
            }
        }

        func delete(ids: [CKSubscription.ID]) async throws {
            requests.append("delete")
        }
    }

    /// Delegates to a fake engine, but reports the account identity a live driver would.
    private actor AccountIdentityDriver: CloudKitEngineDriver {
        private let inner: FakeMediaDriver
        private let identity: Result<CloudKitAccountIdentity?, Error>

        init(inner: FakeMediaDriver, identity: Result<CloudKitAccountIdentity?, Error>) {
            self.inner = inner
            self.identity = identity
        }

        var events: AsyncStream<CloudKitEngineEvent> { get async { await inner.events } }
        nonisolated var supportsAtomicSend: Bool { true }
        nonisolated func isValidStateData(_ data: Data) -> Bool { true }

        func currentAccountIdentity() async throws -> CloudKitAccountIdentity? {
            try identity.get()
        }

        func ensureZone() async throws { try await inner.ensureZone() }
        func ensureZone(_ zoneID: CKRecordZone.ID) async throws { try await inner.ensureZone(zoneID) }
        func fetchChanges() async throws { try await inner.fetchChanges() }
        func fetchChanges(zoneIDs: Set<CKRecordZone.ID>) async throws {
            try await inner.fetchChanges(zoneIDs: zoneIDs)
        }
        func fetchRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord] {
            try await inner.fetchRecords(ids)
        }
        func fetchRecordsIfPresent(_ ids: [CKRecord.ID], desiredKeys: [CKRecord.FieldKey]?) async throws -> [CKRecord] {
            try await inner.fetchRecordsIfPresent(ids, desiredKeys: desiredKeys)
        }
        func saveRecordRaw(_ record: CKRecord, progress: @escaping @Sendable (Double) -> Void) async throws {
            try await inner.saveRecordRaw(record, progress: progress)
        }
        func fetchAssetRecordRaw(_ id: CKRecord.ID, assetField: String, to destination: URL,
                                 progress: @escaping @Sendable (Double) -> Void) async throws -> CKRecord {
            try await inner.fetchAssetRecordRaw(id, assetField: assetField, to: destination, progress: progress)
        }
        func deleteRecordsRaw(_ ids: [CKRecord.ID]) async throws { try await inner.deleteRecordsRaw(ids) }
        func sendChanges() async throws { try await inner.sendChanges() }
        func sendChangesAtomically(saves: [CKRecord.ID], deletes: [CKRecord.ID]) async throws {
            try await inner.sendChangesAtomically(saves: saves, deletes: deletes)
        }
        func cancelOperations() async { await inner.cancelOperations() }
        func resetZoneBootstrap() async { await inner.resetZoneBootstrap() }
        func addPendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange]) async {
            await inner.addPendingRecordZoneChanges(changes)
        }
    }

    private let ownerToken = "owner-token-secret-12345"

    private func database(_ id: String) -> CKDatabaseSubscription {
        let subscription = CKDatabaseSubscription(subscriptionID: id)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        return subscription
    }

    private func zone(_ id: String) -> CKRecordZoneSubscription {
        CKRecordZoneSubscription(
            zoneID: CKRecordZone.ID(zoneName: "WiltedLibraryZone", ownerName: CKCurrentUserDefaultName),
            subscriptionID: id)
    }

    private func query(_ id: String) -> CKQuerySubscription {
        CKQuerySubscription(
            recordType: "LibraryEntryRecord", predicate: NSPredicate(value: true), subscriptionID: id,
            options: [.firesOnRecordCreation, .firesOnRecordUpdate, .firesOnRecordDeletion])
    }

    private func makeTransport(
        store: any CloudKitSubscriptionStore,
        identity: Result<CloudKitAccountIdentity?, Error> = .success(nil),
        counters: CloudKitOperationCounters? = nil
    ) throws -> (transport: CloudKitLibraryTransport, server: FakeMediaServer) {
        let server = FakeMediaServer()
        let outbox = CloudKitLibraryOutbox()
        let inner = FakeMediaDriver(server: server, outbox: outbox)
        let driver = AccountIdentityDriver(inner: inner, identity: identity)
        let transport = try CloudKitLibraryTransport(
            deviceID: "mac", isLibraryWriter: true, driver: driver, driverFactory: { _ in driver },
            outbox: outbox, counters: counters, subscriptionStore: store)
        return (transport, server)
    }

    private func observeOwner(_ transport: CloudKitLibraryTransport) async {
        await transport.handleAccountChange(
            .signIn, CloudKitAccountIdentity(currentOwnerToken: ownerToken))
    }

    func testNoObservedOwnerOrFailedOwnerCheckIssuesNoSubscriptionRequest() async throws {
        let noOwnerStore = RecordingSubscriptionStore()
        let (noOwner, _) = try makeTransport(store: noOwnerStore)
        let noOwnerResult = await noOwner.ensurePhoneWakeSubscription()
        XCTAssertFalse(noOwnerResult)
        let noOwnerRequests = await noOwnerStore.requests
        XCTAssertTrue(noOwnerRequests.isEmpty, "no owner observed means no subscription request")

        let failingStore = RecordingSubscriptionStore()
        let (failing, _) = try makeTransport(
            store: failingStore, identity: .failure(CKError(.networkFailure)))
        await observeOwner(failing)
        let first = await failing.ensurePhoneWakeSubscription()
        let second = await failing.ensurePhoneWakeSubscription()
        XCTAssertFalse(first)
        XCTAssertFalse(second)
        let failingRequests = await failingStore.requests
        XCTAssertTrue(failingRequests.isEmpty, "a failed owner check means no subscription request")
        let failuresLogged = await failing.phoneWakeSubscription.failureLogCount
        XCTAssertEqual(failuresLogged, 1, "the same failure is logged once")
    }

    func testAnAccountChangeBetweenListAndDeleteIssuesNoDelete() async throws {
        let store = RecordingSubscriptionStore([database("other-db-a")])
        let (transport, _) = try makeTransport(
            store: store, identity: .success(CloudKitAccountIdentity(currentOwnerToken: ownerToken)))
        await observeOwner(transport)
        await store.setOnList { await transport.expireOwnerLookup() }

        let ensured = await transport.ensurePhoneWakeSubscription()

        XCTAssertFalse(ensured)
        let requests = await store.requests
        XCTAssertEqual(requests, ["save", "list"], "an account change after the list stops the delete")
        let subscriptions = await store.subscriptions
        XCTAssertTrue(subscriptions.contains { $0.subscriptionID == "other-db-a" })
    }

    func testHangingSubscriptionRequestLeavesPlayingCheckpointPublishedWithinASecond() async throws {
        let store = HangingSubscriptionStore()
        let (transport, _) = try makeTransport(
            store: store, identity: .success(CloudKitAccountIdentity(currentOwnerToken: ownerToken)))
        await observeOwner(transport)
        await transport.setPhoneWakeSubscriptionTimeout(0.05)

        let ensureTask = Task { await transport.ensurePhoneWakeSubscription() }
        await store.waitUntilRequestEntered()

        let clock = ContinuousClock()
        let began = clock.now
        try await transport.publish(try makePosition(device: "mac", entry: "ep-1"), as: .nowPlaying)
        let elapsed = clock.now - began
        XCTAssertLessThan(elapsed, .seconds(1), "a playing checkpoint never waits behind the subscription request")

        let ensured = await ensureTask.value
        XCTAssertFalse(ensured, "a hanging subscription request is abandoned after the timeout")
        await store.release()
        let requests = await store.requests
        XCTAssertEqual(requests, ["save"])
    }

    func testTenCallsAfterOneSuccessIssueNoFurtherRequestAndReportCountsOnly() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("subscription-report-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("cloudkit-operations.log")
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        let counters = CloudKitOperationCounters(
            clock: { fixed }, startLoggingTask: false,
            archive: CloudKitOperationArchive(url: file))
        let store = RecordingSubscriptionStore([
            database("other-db-a"), database("other-db-b"), zone("zone-sub"), query("query-sub"),
        ])
        let (transport, _) = try makeTransport(
            store: store, identity: .success(CloudKitAccountIdentity(currentOwnerToken: ownerToken)),
            counters: counters)
        await observeOwner(transport)

        let first = await transport.ensurePhoneWakeSubscription()
        XCTAssertTrue(first)
        let requestsAfterSuccess = await store.requests
        XCTAssertEqual(requestsAfterSuccess, ["save", "list", "delete"])
        for _ in 0..<10 {
            let ensured = await transport.ensurePhoneWakeSubscription()
            XCTAssertTrue(ensured)
        }
        let requests = await store.requests
        XCTAssertEqual(requests, requestsAfterSuccess, "ten calls after one success issue no further request")

        let text = try String(contentsOf: file, encoding: .utf8)
        let reportLines = text.split(separator: "\n").map(String.init).filter {
            $0.contains("phone wake subscription:")
        }
        XCTAssertEqual(reportLines.count, 1)
        let reportLine = try XCTUnwrap(reportLines.first)
        XCTAssertTrue(reportLine.contains("kept=1"), reportLine)
        XCTAssertTrue(reportLine.contains("removedDatabase=2"), reportLine)
        XCTAssertTrue(reportLine.contains("leftZone=1"), reportLine)
        XCTAssertTrue(reportLine.contains("leftQuery=1"), reportLine)
        for forbidden in [PhoneWakeNames.subscriptionID, "other-db-a", "other-db-b", "zone-sub",
                          "query-sub", ownerToken, "wake:phone"] {
            XCTAssertFalse(reportLine.contains(forbidden), "report line must not contain \(forbidden)")
        }
    }
}
