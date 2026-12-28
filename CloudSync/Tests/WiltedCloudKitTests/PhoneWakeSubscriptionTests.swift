import CloudKit
import Foundation
import XCTest
@testable import WiltedCloudKit

/// The single wake-record database subscription: save it, keep it, and remove every other database
/// subscription while leaving zone and query subscriptions alone.
final class PhoneWakeSubscriptionTests: XCTestCase {
    private actor FakeSubscriptionStore: CloudKitSubscriptionStore {
        private(set) var subscriptions: [CKSubscription]
        private(set) var requests: [String] = []
        private(set) var deleted: [[CKSubscription.ID]] = []
        private var deleteError: Error?
        /// When true, a save of an identifier the server already holds leaves the server copy as it
        /// was, as if CloudKit did not replace a subscription in place.
        private var savesKeepExisting = false
        private var requestLog: (@Sendable (String) async -> Void)?

        init(_ subscriptions: [CKSubscription] = []) {
            self.subscriptions = subscriptions
        }

        func setDeleteError(_ error: Error?) { deleteError = error }
        func setSavesKeepExisting(_ value: Bool) { savesKeepExisting = value }
        func setRequestLog(_ log: @escaping @Sendable (String) async -> Void) { requestLog = log }

        func allSubscriptions() async throws -> [CKSubscription] {
            requests.append("list")
            await requestLog?("list")
            return subscriptions
        }

        func save(_ subscription: CKSubscription) async throws {
            requests.append("save")
            await requestLog?("save")
            if savesKeepExisting, subscriptions.contains(where: { $0.subscriptionID == subscription.subscriptionID }) { return }
            subscriptions.removeAll { $0.subscriptionID == subscription.subscriptionID }
            subscriptions.append(subscription)
        }

        func delete(ids: [CKSubscription.ID]) async throws {
            requests.append("delete")
            deleted.append(ids)
            await requestLog?("delete")
            if let deleteError { throw deleteError }
            subscriptions.removeAll { ids.contains($0.subscriptionID) }
        }
    }

    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func append(_ entry: String) { lock.withLock { entries.append(entry) } }
        var values: [String] { lock.withLock { entries } }
    }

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

    func testEnsureKeepsOnlyTheFilteredWakeSubscriptionAndLeavesZoneAndQuery() async throws {
        let store = FakeSubscriptionStore([
            database("other-db-a"), database("other-db-b"), zone("zone-sub"), query("query-sub"),
        ])
        let log = RequestLog()
        await store.setRequestLog { entry in log.append(entry) }

        let report = try await PhoneWakeSubscription.ensure(store: store) {
            log.append("check")
        }

        XCTAssertEqual(report, PhoneWakeSubscriptionReport(
            kept: 1, removedDatabase: 2, leftZone: 1, leftQuery: 1))
        let subscriptions = await store.subscriptions
        let databaseSubscriptions = subscriptions.compactMap { $0 as? CKDatabaseSubscription }
        XCTAssertEqual(databaseSubscriptions.count, 1)
        let wake = try XCTUnwrap(databaseSubscriptions.first)
        XCTAssertEqual(wake.subscriptionID, PhoneWakeNames.subscriptionID)
        XCTAssertEqual(wake.subscriptionType, .database)
        XCTAssertEqual(wake.recordType, PhoneWakeNames.recordType)
        let info = try XCTUnwrap(wake.notificationInfo)
        XCTAssertTrue(info.shouldSendContentAvailable)
        XCTAssertNil(info.alertBody)
        XCTAssertNil(info.title)
        XCTAssertNil(info.subtitle)
        XCTAssertNil(info.soundName)
        XCTAssertFalse(info.shouldBadge)
        XCTAssertFalse(info.shouldSendMutableContent)
        XCTAssertTrue((info.desiredKeys ?? []).isEmpty)
        XCTAssertEqual(subscriptions.map(\.subscriptionID).sorted(),
                       [PhoneWakeNames.subscriptionID, "query-sub", "zone-sub"].sorted())
        let requests = await store.requests
        XCTAssertEqual(requests, ["save", "list", "delete"])
        let deleted = await store.deleted
        XCTAssertEqual(deleted, [["other-db-a", "other-db-b"]])
        XCTAssertEqual(log.values, ["check", "save", "check", "list", "check", "delete"])
    }

    func testSecondEnsureDeletesNothingAndReportsZeroRemoved() async throws {
        let store = FakeSubscriptionStore([database("other-db-a"), zone("zone-sub"), query("query-sub")])
        let first = try await PhoneWakeSubscription.ensure(store: store)
        XCTAssertEqual(first.removedDatabase, 1)
        let requestsAfterFirst = await store.requests
        let deletesAfterFirst = await store.deleted

        let second = try await PhoneWakeSubscription.ensure(store: store)

        XCTAssertEqual(second, PhoneWakeSubscriptionReport(
            kept: 1, removedDatabase: 0, leftZone: 1, leftQuery: 1))
        let requests = await store.requests
        XCTAssertEqual(requests, requestsAfterFirst + ["save", "list"])
        let deleted = await store.deleted
        XCTAssertEqual(deleted, deletesAfterFirst, "a second ensure issues no delete")
    }

    func testFilterOffSavesTheSameIdentifierWithNoRecordType() async throws {
        let store = FakeSubscriptionStore()
        let report = try await PhoneWakeSubscription.ensure(store: store, recordType: nil)

        XCTAssertEqual(report, PhoneWakeSubscriptionReport(
            kept: 1, removedDatabase: 0, leftZone: 0, leftQuery: 0))
        let subscriptions = await store.subscriptions
        let saved = try XCTUnwrap(subscriptions.compactMap { $0 as? CKDatabaseSubscription }.first)
        XCTAssertEqual(saved.subscriptionID, PhoneWakeNames.subscriptionID)
        XCTAssertNil(saved.recordType)
        XCTAssertEqual(saved.notificationInfo?.shouldSendContentAvailable, true)
    }

    func testAServerCopyWithADifferentFilterIsDeletedAndSavedAgain() async throws {
        // The sync engine, or an earlier save, left the wake identifier on the server unfiltered.
        let store = FakeSubscriptionStore([database(PhoneWakeNames.subscriptionID)])
        await store.setSavesKeepExisting(true)
        let report = try await PhoneWakeSubscription.ensure(store: store, recordType: PhoneWakeNames.recordType)

        XCTAssertEqual(report, PhoneWakeSubscriptionReport(
            kept: 1, removedDatabase: 0, leftZone: 0, leftQuery: 0, refiltered: 1))
        let requests = await store.requests
        XCTAssertEqual(requests, ["save", "list", "delete", "save"])
        let subscriptions = await store.subscriptions
        let saved = try XCTUnwrap(subscriptions.compactMap { $0 as? CKDatabaseSubscription }.first)
        XCTAssertEqual(subscriptions.count, 1)
        XCTAssertEqual(saved.recordType, PhoneWakeNames.recordType)

        let again = try await PhoneWakeSubscription.ensure(store: store, recordType: PhoneWakeNames.recordType)
        XCTAssertEqual(again.refiltered, 0, "a matching server copy is left alone")
        XCTAssertEqual(again.kept, 1)
    }

    func testDeleteAlreadyGoneReturnsReportAndNetworkFailureRaises() async throws {
        let gone = FakeSubscriptionStore([database("other-db-a")])
        await gone.setDeleteError(CKError(.unknownItem))
        let report = try await PhoneWakeSubscription.ensure(store: gone)
        XCTAssertEqual(report, PhoneWakeSubscriptionReport(
            kept: 1, removedDatabase: 1, leftZone: 0, leftQuery: 0))

        let failed = FakeSubscriptionStore([database("other-db-a")])
        await failed.setDeleteError(CKError(.networkFailure))
        do {
            _ = try await PhoneWakeSubscription.ensure(store: failed)
            XCTFail("a network failure deleting another database subscription must raise")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .networkFailure)
        }
    }
}
