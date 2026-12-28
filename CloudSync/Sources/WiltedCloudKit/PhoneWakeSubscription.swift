import CloudKit
import Foundation

/// The subscription database requests the phone wake subscription needs, so the ensure logic can be
/// tested without contacting CloudKit.
public protocol CloudKitSubscriptionStore: Sendable {
    /// Every subscription in the private database, database, zone and query subscriptions alike.
    func allSubscriptions() async throws -> [CKSubscription]
    /// Saves one subscription, replacing a server copy with the same identifier.
    func save(_ subscription: CKSubscription) async throws
    /// Deletes the subscriptions with `ids`, in one request. A subscription the server no longer has
    /// is treated as deleted; any other failure throws.
    func delete(ids: [CKSubscription.ID]) async throws
}

/// A live `CloudKitSubscriptionStore` over one `CKDatabase`.
public struct LiveCloudKitSubscriptionStore: CloudKitSubscriptionStore {
    private let database: CKDatabase

    public init(database: CKDatabase) {
        self.database = database
    }

    public func allSubscriptions() async throws -> [CKSubscription] {
        try await database.allSubscriptions()
    }

    public func save(_ subscription: CKSubscription) async throws {
        _ = try await database.save(subscription)
    }

    public func delete(ids: [CKSubscription.ID]) async throws {
        guard !ids.isEmpty else { return }
        let outcome = try await database.modifySubscriptions(saving: [], deleting: ids)
        var firstFailure: Error?
        for id in ids {
            guard case let .failure(error)? = outcome.deleteResults[id] else { continue }
            if (error as? CKError)?.code == .unknownItem { continue }
            if firstFailure == nil { firstFailure = error }
        }
        if let firstFailure { throw firstFailure }
    }
}

/// Counts of what one subscription pass found and changed. Carries no identifiers.
public struct PhoneWakeSubscriptionReport: Equatable, Sendable, CustomStringConvertible {
    /// The one wake subscription that is now saved.
    public let kept: Int
    /// Other database subscriptions deleted by this pass.
    public let removedDatabase: Int
    /// Zone subscriptions left untouched.
    public let leftZone: Int
    /// Query subscriptions left untouched.
    public let leftQuery: Int
    /// 1 when the server's copy of the wake subscription had a different record-type filter after the
    /// save (a save did not replace it in place, or the sync engine created it first) and it was
    /// deleted and saved again; otherwise 0.
    public let refiltered: Int

    public init(kept: Int, removedDatabase: Int, leftZone: Int, leftQuery: Int, refiltered: Int = 0) {
        self.kept = kept
        self.removedDatabase = removedDatabase
        self.leftZone = leftZone
        self.leftQuery = leftQuery
        self.refiltered = refiltered
    }

    public var description: String {
        "kept=\(kept) removedDatabase=\(removedDatabase) leftZone=\(leftZone) leftQuery=\(leftQuery) "
            + "refiltered=\(refiltered)"
    }
}

/// The single wake-record database subscription both devices keep.
public enum PhoneWakeSubscription {
    /// Builds the subscription to save: a silent database subscription, optionally limited to the
    /// wake record type. `recordType` is nil when the filter is off.
    public static func databaseSubscription(
        subscriptionID: CKSubscription.ID = PhoneWakeNames.subscriptionID,
        recordType: CKRecord.RecordType? = PhoneWakeNames.filterEnabled ? PhoneWakeNames.recordType : nil
    ) -> CKDatabaseSubscription {
        let subscription = CKDatabaseSubscription(subscriptionID: subscriptionID)
        subscription.recordType = recordType
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        return subscription
    }

    /// Saves the wake subscription, then deletes every other database subscription in one request.
    /// Zone and query subscriptions are left alone. The listed server copy of the wake subscription
    /// is compared with the wanted record-type filter: one that differs is deleted and saved again,
    /// so the filter never depends on a save replacing a subscription in place. `kept` counts the
    /// wake subscription the server listed with the wanted filter, or that was saved again. `beforeEachRequest` runs before the save, the
    /// list and the delete, so the caller can re-check account clearance before each request.
    ///
    /// A delete that reports the subscription already gone counts as deleted; any other failure
    /// throws.
    public static func ensure(
        store: any CloudKitSubscriptionStore,
        subscriptionID: CKSubscription.ID = PhoneWakeNames.subscriptionID,
        recordType: CKRecord.RecordType? = PhoneWakeNames.filterEnabled ? PhoneWakeNames.recordType : nil,
        beforeEachRequest: @escaping @Sendable () async throws -> Void = {}
    ) async throws -> PhoneWakeSubscriptionReport {
        let wanted = databaseSubscription(subscriptionID: subscriptionID, recordType: recordType)
        try await beforeEachRequest()
        try await store.save(wanted)
        try await beforeEachRequest()
        let subscriptions = try await store.allSubscriptions()
        var otherDatabase: [CKSubscription.ID] = []
        var leftZone = 0
        var leftQuery = 0
        var listedWithWantedFilter = false
        var listedWithOtherFilter = false
        for subscription in subscriptions {
            switch subscription.subscriptionType {
            case .database:
                if subscription.subscriptionID != subscriptionID {
                    otherDatabase.append(subscription.subscriptionID)
                } else if (subscription as? CKDatabaseSubscription)?.recordType == recordType {
                    listedWithWantedFilter = true
                } else {
                    listedWithOtherFilter = true
                }
            case .recordZone:
                leftZone += 1
            case .query:
                leftQuery += 1
            @unknown default:
                break
            }
        }
        var removed = 0
        if !otherDatabase.isEmpty {
            try await beforeEachRequest()
            do {
                try await store.delete(ids: otherDatabase)
                removed = otherDatabase.count
            } catch {
                if (error as? CKError)?.code == .unknownItem {
                    removed = otherDatabase.count
                } else {
                    throw error
                }
            }
        }
        var refiltered = 0
        if listedWithOtherFilter {
            try await beforeEachRequest()
            try await store.delete(ids: [subscriptionID])
            try await beforeEachRequest()
            try await store.save(wanted)
            refiltered = 1
        }
        return PhoneWakeSubscriptionReport(
            kept: listedWithWantedFilter || refiltered == 1 ? 1 : 0, removedDatabase: removed,
            leftZone: leftZone, leftQuery: leftQuery, refiltered: refiltered)
    }
}
