import CloudKit
import Foundation
import WiltedCloudKit

/// The engine state `InMemoryCloudKitDriver` serializes: a fetch cursor per zone plus the account
/// owner those cursors were taken under (a different owner invalidates them).
struct InMemoryDriverState: Codable, Sendable {
    var cursors: [InMemoryZoneKey: InMemoryZoneCursor] = [:]
    var ownerToken: String?
}

/// One device's `CloudKitEngineDriver` over a shared `InMemoryCloudKitServer`.
///
/// Mirrors `LiveCloudKitEngineDriver`'s observable contract: fetches and sends report through
/// `events` (`.fetched`, `.stateUpdated`, `.sent`, completion markers), sends take their records
/// from `recordProvider` (the outbox), an atomic send applies all or nothing with
/// `batchRequestFailed` on every other record, and a stale or duplicate create is reported as
/// `serverRecordChanged` carrying the server record. Operation-level faults throw.
public actor InMemoryCloudKitDriver: CloudKitEngineDriver {
    public nonisolated let server: InMemoryCloudKitServer
    private nonisolated let id = UUID()
    private let stream: AsyncStream<CloudKitEngineEvent>
    private let continuation: AsyncStream<CloudKitEngineEvent>.Continuation
    private let zoneID: CKRecordZone.ID
    private let recordProvider: @Sendable (CKRecord.ID) -> CKRecord?
    private var state: InMemoryDriverState
    private var pending: [CKSyncEngine.PendingRecordZoneChange] = []

    /// - Parameters:
    ///   - server: The shared server this device talks to.
    ///   - zoneID: The zone `ensureZone()` creates and `fetchChanges()` covers.
    ///   - stateData: A serialization previously reported through `.stateUpdated`; `nil` starts empty.
    ///   - recordProvider: Resolves the records of pending saves, as the production outbox does.
    public init(server: InMemoryCloudKitServer, zoneID: CKRecordZone.ID, stateData: Data? = nil,
                recordProvider: @escaping @Sendable (CKRecord.ID) -> CKRecord?) {
        self.server = server
        self.zoneID = zoneID
        self.recordProvider = recordProvider
        self.state = stateData.flatMap { try? JSONDecoder().decode(InMemoryDriverState.self, from: $0) } ?? InMemoryDriverState()
        (stream, continuation) = AsyncStream<CloudKitEngineEvent>.makeStream()
        server.registerDriver(id: id, continuation: continuation)
    }

    deinit {
        server.unregisterDriver(id: id)
        continuation.finish()
    }

    public var events: AsyncStream<CloudKitEngineEvent> { get async { stream } }
    public nonisolated var supportsAtomicSend: Bool { true }

    public nonisolated func isValidStateData(_ data: Data) -> Bool {
        data.isEmpty || (try? JSONDecoder().decode(InMemoryDriverState.self, from: data)) != nil
    }

    public func currentAccountIdentity() async throws -> CloudKitAccountIdentity? {
        try await server.resolveCurrentAccountIdentity()
    }

    public func ensureZone() async throws { try await server.ensureZone(zoneID) }
    public func ensureZone(_ zoneID: CKRecordZone.ID) async throws { try await server.ensureZone(zoneID) }
    public func resetZoneBootstrap() async {}
    public func cancelOperations() async {}

    public func addPendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange]) async {
        pending.append(contentsOf: changes)
    }

    // MARK: Fetch

    public func fetchChanges() async throws { try await fetchChanges(zoneIDs: [zoneID]) }

    public func fetchChanges(zoneIDs: Set<CKRecordZone.ID>) async throws {
        continuation.yield(.willFetch)
        let outcome = try await server.fetchZoneChanges(
            zoneIDs: zoneIDs, cursors: state.cursors, stateOwnerToken: state.ownerToken)
        state.cursors = outcome.updatedCursors
        state.ownerToken = outcome.ownerToken
        if !outcome.modifications.isEmpty || !outcome.deletions.isEmpty {
            continuation.yield(.fetched(modifications: outcome.modifications, deletions: outcome.deletions))
        }
        continuation.yield(.didFetchRecordZoneChanges)
        yieldState()
        continuation.yield(.fetchCompleted)
    }

    public func fetchRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord] {
        try await server.fetchRecords(ids)
    }

    public func fetchRecordsIfPresent(_ ids: [CKRecord.ID], desiredKeys: [CKRecord.FieldKey]?) async throws -> [CKRecord] {
        try await server.fetchRecordsIfPresent(ids, desiredKeys: desiredKeys)
    }

    // MARK: Send

    public func sendChanges() async throws {
        let requested = pending
        pending = []
        let (saves, deletes) = resolve(requested)
        continuation.yield(.willSend)
        let outcome = try await server.applyNonAtomicSend(saves: saves, deletes: deletes)
        report(outcome)
    }

    public func sendChangesAtomically(saves: [CKRecord.ID], deletes: [CKRecord.ID]) async throws {
        let requested = saves.map { CKSyncEngine.PendingRecordZoneChange.saveRecord($0) }
            + deletes.map { CKSyncEngine.PendingRecordZoneChange.deleteRecord($0) }
        pending.removeAll { requested.contains($0) }
        let (records, ids) = resolve(requested)
        // All or nothing: a save whose record is missing from the outbox sends nothing, as the live batch does.
        guard records.count == saves.count else { return }
        continuation.yield(.willSend)
        let outcome = try await server.applyAtomicSend(saves: records, deletes: ids)
        report(outcome)
    }

    // MARK: Raw operations

    public func saveRecordRaw(_ record: CKRecord, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await server.saveRecordRaw(record)
        progress(1)
    }

    public func fetchAssetRecordRaw(_ id: CKRecord.ID, assetField: String, to destination: URL,
                                    progress: @escaping @Sendable (Double) -> Void) async throws -> CKRecord {
        let record = try await server.fetchAssetRecordRaw(id, assetField: assetField, to: destination)
        progress(1)
        return record
    }

    public func deleteRecordsRaw(_ ids: [CKRecord.ID]) async throws { try await server.deleteRecordsRaw(ids) }

    // MARK: Helpers

    private func resolve(_ changes: [CKSyncEngine.PendingRecordZoneChange]) -> (saves: [CKRecord], deletes: [CKRecord.ID]) {
        var saves: [CKRecord] = [], deletes: [CKRecord.ID] = []
        for change in changes {
            switch change {
            case let .saveRecord(id): if let record = recordProvider(id) { saves.append(record) }
            case let .deleteRecord(id): deletes.append(id)
            @unknown default: break
            }
        }
        return (saves, deletes)
    }

    private func report(_ outcome: InMemorySendOutcome) {
        continuation.yield(.sent(saved: outcome.saved, failed: outcome.failedSaves,
                                 deleted: outcome.deleted, failedDeletes: outcome.failedDeletes))
        yieldState()
        continuation.yield(.sendCompleted)
    }

    private func yieldState() {
        if let data = try? JSONEncoder().encode(state) { continuation.yield(.stateUpdated(data)) }
    }
}
