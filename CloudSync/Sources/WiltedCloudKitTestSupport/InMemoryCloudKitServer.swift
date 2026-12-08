import CloudKit
import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary

/// Serializable identity of a `CKRecordZone.ID` for in-memory zone partitioning and cursors.
public struct InMemoryZoneKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public let zoneName: String
    public let ownerName: String

    public init(_ zoneID: CKRecordZone.ID) {
        self.zoneName = zoneID.zoneName
        self.ownerName = zoneID.ownerName
    }

    public var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName)
    }

    public var description: String { "\(ownerName)/\(zoneName)" }
}

/// Cursor into one zone's change log inside `InMemoryCloudKitServer`.
public struct InMemoryZoneCursor: Hashable, Codable, Sendable {
    public let zoneGeneration: UInt64
    public let sequence: UInt64

    public init(zoneGeneration: UInt64, sequence: UInt64) {
        self.zoneGeneration = zoneGeneration
        self.sequence = sequence
    }
}

/// Per-record failure scripted against `InMemoryCloudKitServer`.
public struct ScriptedCloudKitRecordFailure: Sendable {
    public let code: CKError.Code
    public let retryAfterSeconds: TimeInterval?
    public let beforeFailing: (@Sendable () async -> Void)?

    public init(
        code: CKError.Code,
        retryAfterSeconds: TimeInterval? = nil,
        beforeFailing: (@Sendable () async -> Void)? = nil
    ) {
        self.code = code
        self.retryAfterSeconds = retryAfterSeconds
        self.beforeFailing = beforeFailing
    }
}

/// Result of a save/delete batch evaluated by `InMemoryCloudKitServer`.
struct InMemorySendOutcome: @unchecked Sendable {
    var saved: [CKRecord] = []
    var failedSaves: [CloudKitRecordFailure] = []
    var deleted: [CKRecord.ID] = []
    var failedDeletes: [CKRecord.ID: CKError] = [:]
}

/// Result of a zone change fetch evaluated by `InMemoryCloudKitServer`.
struct InMemoryFetchOutcome: @unchecked Sendable {
    var modifications: [CKRecord]
    var deletions: [CloudKitRecordDeletion]
    var updatedCursors: [InMemoryZoneKey: InMemoryZoneCursor]
    var ownerToken: String?
}

/// Shared in-memory CloudKit private-database fixture supporting multiple `InMemoryCloudKitDriver`
/// endpoints, per-zone records with server change tags and modification dates, optimistic
/// concurrency (`serverRecordChanged` carrying the server record on creates of existing records or
/// stale saves), all-or-nothing atomic batches with `batchRequestFailed`, and scripted faults.
public actor InMemoryCloudKitServer {
    public static let defaultOwnerToken = CloudKitAccountIdentity.token(for: "_in-memory-default-owner")

    struct StoredRecord {
        var record: CKRecord
        var assetBytes: [String: Data]
        var sequence: UInt64
    }

    struct DeletedRecord {
        var recordID: CKRecord.ID
        var recordType: String
        var sequence: UInt64
    }

    struct ZoneState {
        let generation: UInt64
        var records: [String: StoredRecord] = [:]
        var deletions: [String: DeletedRecord] = [:]
    }

    struct OwnerPartition {
        var zones: [InMemoryZoneKey: ZoneState] = [:]
        var nextZoneGeneration: [InMemoryZoneKey: UInt64] = [:]
        var resetZones: Set<InMemoryZoneKey> = []
    }

    struct ScriptedOperationFailure {
        let code: CKError.Code
        let retryAfterSeconds: TimeInterval?
    }

    final class DriverRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [UUID: AsyncStream<CloudKitEngineEvent>.Continuation] = [:]

        func register(id: UUID, continuation: AsyncStream<CloudKitEngineEvent>.Continuation) {
            lock.withLock { continuations[id] = continuation }
        }

        func unregister(id: UUID) {
            _ = lock.withLock { continuations.removeValue(forKey: id) }
        }

        func broadcast(_ event: CloudKitEngineEvent) {
            let targets = lock.withLock { Array(continuations.values) }
            for continuation in targets {
                continuation.yield(event)
            }
        }
    }

    public private(set) var ownerToken: String?
    var partitions: [String: OwnerPartition] = [:]
    var nextSequence: UInt64 = 0
    var nextTagCounter: UInt64 = 0
    var nextTimestampSeconds: TimeInterval = 1_700_000_000
    var scriptedOperationFailures: [ScriptedOperationFailure] = []
    var scriptedFetchHolds: [@Sendable () async -> Void] = []
    var scriptedRecordFailures: [CKRecord.ID: [ScriptedCloudKitRecordFailure]] = [:]
    nonisolated let registry = DriverRegistry()

    /// Creates an in-memory CloudKit server signed in as `ownerToken` (or signed out when `nil`).
    public init(ownerToken: String? = InMemoryCloudKitServer.defaultOwnerToken) {
        self.ownerToken = ownerToken
    }

    // MARK: - Driver registration

    nonisolated func registerDriver(
        id: UUID,
        continuation: AsyncStream<CloudKitEngineEvent>.Continuation
    ) {
        registry.register(id: id, continuation: continuation)
    }

    nonisolated func unregisterDriver(id: UUID) {
        registry.unregister(id: id)
    }

    // MARK: - Account & fault scripting

    /// Switches the active iCloud account owner and optionally broadcasts `.accountChanged(.switchAccounts)`
    /// to every connected `InMemoryCloudKitDriver`.
    public func switchOwner(to newOwnerToken: String, notifyDrivers: Bool = true) {
        ownerToken = newOwnerToken
        guard notifyDrivers else { return }
        let identity = CloudKitAccountIdentity(currentOwnerToken: newOwnerToken, hadPreviousOwner: true)
        registry.broadcast(.accountChanged(.switchAccounts, identity: identity))
    }

    /// Signs out the active iCloud account and optionally broadcasts `.accountChanged(.signOut)`.
    public func signOut(notifyDrivers: Bool = true) {
        ownerToken = nil
        guard notifyDrivers else { return }
        let identity = CloudKitAccountIdentity(currentOwnerToken: nil, hadPreviousOwner: true)
        registry.broadcast(.accountChanged(.signOut, identity: identity))
    }

    /// Signs in `newOwnerToken` and optionally broadcasts `.accountChanged(.signIn)`.
    public func signIn(
        ownerToken newOwnerToken: String,
        hadPreviousOwner: Bool = false,
        notifyDrivers: Bool = true
    ) {
        ownerToken = newOwnerToken
        guard notifyDrivers else { return }
        let identity = CloudKitAccountIdentity(
            currentOwnerToken: newOwnerToken,
            hadPreviousOwner: hadPreviousOwner
        )
        registry.broadcast(.accountChanged(.signIn, identity: identity))
    }

    /// Scripts `requestRateLimited` carrying `CKErrorRetryAfterKey` for the next `count` operations.
    public func scriptRateLimit(retryAfterSeconds: TimeInterval, count: Int = 1) {
        scriptOperationFailure(code: .requestRateLimited, retryAfterSeconds: retryAfterSeconds, count: count)
    }

    /// Scripts an operation-level `CKError` for the next `count` server requests.
    public func scriptOperationFailure(
        code: CKError.Code,
        retryAfterSeconds: TimeInterval? = nil,
        count: Int = 1
    ) {
        guard count > 0 else { return }
        for _ in 0..<count {
            scriptedOperationFailures.append(
                ScriptedOperationFailure(code: code, retryAfterSeconds: retryAfterSeconds)
            )
        }
    }

    /// Scripts a per-record `CKError` for the next `count` operations touching `id`.
    public func scriptRecordFailure(
        for id: CKRecord.ID,
        code: CKError.Code,
        retryAfterSeconds: TimeInterval? = nil,
        count: Int = 1,
        beforeFailing: (@Sendable () async -> Void)? = nil
    ) {
        guard count > 0 else { return }
        let entry = ScriptedCloudKitRecordFailure(
            code: code,
            retryAfterSeconds: retryAfterSeconds,
            beforeFailing: beforeFailing
        )
        for _ in 0..<count {
            scriptedRecordFailures[id, default: []].append(entry)
        }
    }

    /// Scripts a per-record `CKError` by record name inside `zoneID`.
    public func scriptRecordFailure(
        recordName: String,
        in zoneID: CKRecordZone.ID = LibraryRecordMapper().zoneID,
        code: CKError.Code,
        retryAfterSeconds: TimeInterval? = nil,
        count: Int = 1,
        beforeFailing: (@Sendable () async -> Void)? = nil
    ) {
        scriptRecordFailure(
            for: CKRecord.ID(recordName: recordName, zoneID: zoneID),
            code: code,
            retryAfterSeconds: retryAfterSeconds,
            count: count,
            beforeFailing: beforeFailing
        )
    }

    /// Clears all pending scripted operation and per-record failures.
    public func clearScriptedFailures() {
        scriptedOperationFailures.removeAll()
        scriptedRecordFailures.removeAll()
    }

    /// Deletes `zoneID` on the server so existing engine state tokens and zone bootstraps see a reset.
    /// Holds the next targeted fetch after it has read its records and before it returns them, running
    /// `hold` meanwhile: the caller then receives what the server held when the read began.
    public func holdNextFetch(_ hold: @escaping @Sendable () async -> Void) { scriptedFetchHolds.append(hold) }

    public func resetZone(_ zoneID: CKRecordZone.ID = LibraryRecordMapper().zoneID) {
        guard let owner = ownerToken else { return }
        let key = InMemoryZoneKey(zoneID)
        var partition = partitions[owner, default: OwnerPartition()]
        let currentGen = partition.zones[key]?.generation ?? partition.nextZoneGeneration[key] ?? 1
        partition.zones.removeValue(forKey: key)
        partition.nextZoneGeneration[key] = currentGen + 1
        partition.resetZones.insert(key)
        partitions[owner] = partition
    }

    /// Resets every zone currently present in the active owner's private database.
    public func resetAllZones() {
        guard let owner = ownerToken, let partition = partitions[owner] else { return }
        for key in partition.zones.keys {
            resetZone(key.zoneID)
        }
    }

    // MARK: - Inspection

    /// Returns a detached copy of the stored record for `id` under the current owner, if present.
    public func record(for id: CKRecord.ID) -> CKRecord? {
        guard let owner = ownerToken,
              let stored = partitions[owner]?.zones[InMemoryZoneKey(id.zoneID)]?.records[id.recordName] else {
            return nil
        }
        return InMemoryStampedCKRecord.clone(stored.record)
    }

    /// Returns detached copies of all live records in `zoneID` under the current owner.
    public func records(in zoneID: CKRecordZone.ID = LibraryRecordMapper().zoneID) -> [CKRecord] {
        guard let owner = ownerToken,
              let zone = partitions[owner]?.zones[InMemoryZoneKey(zoneID)] else {
            return []
        }
        return zone.records.values
            .sorted { $0.record.recordID.recordName < $1.record.recordID.recordName }
            .map { InMemoryStampedCKRecord.clone($0.record) }
    }

    /// Returns detached copies of all live records across all zones of the current owner.
    public func allRecords() -> [CKRecord] {
        guard let owner = ownerToken, let partition = partitions[owner] else { return [] }
        return partition.zones.values
            .flatMap(\.records.values)
            .sorted {
                ($0.record.recordID.zoneID.zoneName, $0.record.recordID.recordName)
                    < ($1.record.recordID.zoneID.zoneName, $1.record.recordID.recordName)
            }
            .map { InMemoryStampedCKRecord.clone($0.record) }
    }

    /// Current generation number of `zoneID` if it exists on the server.
    public func zoneGeneration(for zoneID: CKRecordZone.ID = LibraryRecordMapper().zoneID) -> UInt64? {
        guard let owner = ownerToken else { return nil }
        return partitions[owner]?.zones[InMemoryZoneKey(zoneID)]?.generation
    }

}
