import CloudKit
import Foundation
import WiltedCloudKit

/// Every `CloudKitEngineDriver` method `CountingCloudKitDriver` counts, one counter each.
///
/// `ensureZone` (the engine's own zone) and `ensureZoneID` (an explicit zone) are separate
/// protocol methods, as are the unscoped and zone-scoped fetches. `supportsAtomicSend` is a
/// constant property, not an operation, and is not counted.
public enum CloudKitDriverMethod: String, CaseIterable, Sendable {
    case events, currentAccountIdentity, ensureZone, ensureZoneID
    case fetchChanges, fetchChangesInZones, fetchRecords, fetchRecordsIfPresent
    case saveRecordRaw, fetchAssetRecordRaw, deleteRecordsRaw
    case sendChanges, sendChangesAtomically
    case cancelOperations, resetZoneBootstrap, addPendingRecordZoneChanges, isValidStateData
}

/// One driver invocation: what it was asked to carry and what came back, recorded even when it threw.
public struct CloudKitDriverCall: Equatable, Sendable, CustomStringConvertible {
    public let method: CloudKitDriverMethod
    /// Records the call was asked to fetch, send or delete (ids, or the pending changes a flush sent).
    public var requested: Int
    /// Records a targeted fetch returned; nil for a call that returns none, or one that threw.
    public var returned: Int?
    public var threw = false

    /// `method(requested N, returned M)`, with `, threw` for a call that failed.
    public var description: String {
        "\(method.rawValue)(requested \(requested)" + (returned.map { ", returned \($0)" } ?? "") + (threw ? ", threw" : "") + ")"
    }
}

/// Per-method call counts and records carried, plus every call in order, as a printable value.
///
/// `records` aggregates what each method carried: ids requested or sent, and for the two targeted
/// fetches the records returned. The per-call `entries` keep requested and returned separate.
/// Equality compares the aggregates only; compare `entries` (or `recordCalls`) to pin per-call values.
/// Driver operations are not network requests: CKSyncEngine may split or merge them.
public struct CloudKitDriverCounts: Equatable, Sendable, CustomStringConvertible {
    public private(set) var calls: [CloudKitDriverMethod: Int] = [:]
    public private(set) var records: [CloudKitDriverMethod: Int] = [:]
    /// Every call in the order it began.
    public internal(set) var entries: [CloudKitDriverCall] = []

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.calls == rhs.calls && lhs.records == rhs.records }

    public init() {}

    /// Builds expected counts for assertions; a method absent from `calls` or `records` is zero.
    public init(calls: [CloudKitDriverMethod: Int], records: [CloudKitDriverMethod: Int] = [:]) {
        self.calls = calls.filter { $0.value != 0 }
        self.records = records.filter { $0.value != 0 }
    }

    public subscript(method: CloudKitDriverMethod) -> Int { calls[method] ?? 0 }
    public func records(for method: CloudKitDriverMethod) -> Int { records[method] ?? 0 }
    public var totalCalls: Int { calls.values.reduce(0, +) }

    /// The calls that carried or returned records, in order: the ones worth pinning per call.
    public var recordCalls: [CloudKitDriverCall] { entries.filter { $0.requested > 0 || $0.returned != nil } }
    /// Per-call requested counts for `method`, in call order.
    public func requested(for method: CloudKitDriverMethod) -> [Int] { entries.filter { $0.method == method }.map(\.requested) }
    /// Per-call returned counts for `method`, in call order (nil: none returned or the call threw).
    public func returned(for method: CloudKitDriverMethod) -> [Int?] { entries.filter { $0.method == method }.map(\.returned) }

    mutating func note(_ method: CloudKitDriverMethod, records count: Int = 0) {
        calls[method, default: 0] += 1
        records[method, default: 0] += count
    }

    mutating func addRecords(_ method: CloudKitDriverMethod, _ count: Int) { records[method, default: 0] += count }

    /// Counts accumulated since `earlier`, for separating one phase from the next.
    public func since(_ earlier: CloudKitDriverCounts) -> CloudKitDriverCounts {
        var delta = CloudKitDriverCounts()
        for method in CloudKitDriverMethod.allCases {
            delta.calls[method] = self[method] - earlier[method]
            delta.records[method] = records(for: method) - earlier.records(for: method)
        }
        delta.calls = delta.calls.filter { $0.value != 0 }
        delta.records = delta.records.filter { $0.value != 0 }
        delta.entries = Array(entries.dropFirst(earlier.entries.count))
        return delta
    }

    /// `method=calls(records)` for every method called, in declaration order, then the per-call
    /// record entries as `[requested/returned]` lists.
    public var description: String {
        let parts = CloudKitDriverMethod.allCases.compactMap { method -> String? in
            guard self[method] != 0 || records(for: method) != 0 else { return nil }
            return "\(method.rawValue)=\(self[method])(\(records(for: method)) records)"
        }
        guard !parts.isEmpty else { return "no driver calls" }
        let perCall = recordCalls.isEmpty ? "" : "; per call: " + recordCalls.map(\.description).joined(separator: ", ")
        return parts.joined(separator: ", ") + perCall
    }
}

/// A thread-safe tally shared by every `CountingCloudKitDriver` of one device, so engines the
/// transport rebuilds from its driver factory keep counting into the same place.
public final class CloudKitDriverCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = CloudKitDriverCounts()

    public init() {}

    public var snapshot: CloudKitDriverCounts { lock.withLock { counts } }
    public func reset() { lock.withLock { counts = CloudKitDriverCounts() } }

    /// Waits until `method` has been called at least `count` times, polling the tally. Returns false
    /// when `timeoutNanoseconds` passes first. A fixture uses this to let startup work that runs in its
    /// own task (the transport's event subscription) land before it starts counting a round.
    public func waitForCalls(
        _ method: CloudKitDriverMethod, atLeast count: Int = 1, timeoutNanoseconds: UInt64 = 5_000_000_000
    ) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while snapshot[method] < count {
            if DispatchTime.now().uptimeNanoseconds >= deadline { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }
    func note(_ method: CloudKitDriverMethod, records: Int = 0) { lock.withLock { counts.note(method, records: records) } }
    func addRecords(_ method: CloudKitDriverMethod, _ count: Int) { lock.withLock { counts.addRecords(method, count) } }

    /// Records the call before it runs, so a call that throws still has its entry; returns its index.
    func begin(_ method: CloudKitDriverMethod, requested: Int = 0, aggregate: Int? = nil) -> Int {
        lock.withLock {
            counts.note(method, records: aggregate ?? requested)
            counts.entries.append(CloudKitDriverCall(method: method, requested: requested))
            return counts.entries.count - 1
        }
    }

    func finish(_ index: Int, returned: Int?, addingToAggregate method: CloudKitDriverMethod? = nil) {
        lock.withLock {
            // `reset()` may have run mid-call; its entries are gone, so there is nothing to update.
            if counts.entries.indices.contains(index) { counts.entries[index].returned = returned }
            if let method, let returned { counts.addRecords(method, returned) }
        }
    }

    func fail(_ index: Int) { lock.withLock { if counts.entries.indices.contains(index) { counts.entries[index].threw = true } } }

    /// Runs `body` as one logged call: entry first, then returned count on success, `threw` on error.
    func track<T>(_ method: CloudKitDriverMethod, requested: Int = 0, aggregate: Int? = nil,
                  returned: ((T) -> Int)? = nil, aggregateReturned: Bool = false,
                  _ body: () async throws -> T) async throws -> T {
        let index = begin(method, requested: requested, aggregate: aggregate)
        do {
            let value = try await body()
            if let returned { finish(index, returned: returned(value), addingToAggregate: aggregateReturned ? method : nil) }
            return value
        } catch {
            fail(index)
            throw error
        }
    }
}

/// Wraps any `CloudKitEngineDriver`, counting every protocol method separately (a call that
/// throws still counts) and the records each call carried: ids asked for or sent, records returned
/// by targeted fetches, and the pending changes a `sendChanges` flushes.
public final class CountingCloudKitDriver: CloudKitEngineDriver, @unchecked Sendable {
    public let inner: any CloudKitEngineDriver
    public let log: CloudKitDriverCallLog
    private let lock = NSLock()
    private var pendingCount = 0

    public init(inner: any CloudKitEngineDriver, log: CloudKitDriverCallLog = CloudKitDriverCallLog()) {
        self.inner = inner
        self.log = log
    }

    public var events: AsyncStream<CloudKitEngineEvent> {
        get async {
            _ = log.begin(.events)
            return await inner.events
        }
    }

    public nonisolated var supportsAtomicSend: Bool { inner.supportsAtomicSend }

    public nonisolated func isValidStateData(_ data: Data) -> Bool {
        _ = log.begin(.isValidStateData)
        return inner.isValidStateData(data)
    }

    public func currentAccountIdentity() async throws -> CloudKitAccountIdentity? {
        try await log.track(.currentAccountIdentity) { try await inner.currentAccountIdentity() }
    }

    public func ensureZone() async throws {
        try await log.track(.ensureZone) { try await inner.ensureZone() }
    }

    public func ensureZone(_ zoneID: CKRecordZone.ID) async throws {
        try await log.track(.ensureZoneID, requested: 1) { try await inner.ensureZone(zoneID) }
    }

    public func fetchChanges() async throws {
        try await log.track(.fetchChanges) { try await inner.fetchChanges() }
    }

    public func fetchChanges(zoneIDs: Set<CKRecordZone.ID>) async throws {
        try await log.track(.fetchChangesInZones, requested: zoneIDs.count) { try await inner.fetchChanges(zoneIDs: zoneIDs) }
    }

    /// Per-call: ids requested, records returned. The aggregate counts only what came back.
    public func fetchRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord] {
        try await log.track(.fetchRecords, requested: ids.count, aggregate: 0, returned: { $0.count }, aggregateReturned: true) {
            try await inner.fetchRecords(ids)
        }
    }

    public func fetchRecordsIfPresent(_ ids: [CKRecord.ID], desiredKeys: [CKRecord.FieldKey]?) async throws -> [CKRecord] {
        try await log.track(.fetchRecordsIfPresent, requested: ids.count, aggregate: 0, returned: { $0.count }, aggregateReturned: true) {
            try await inner.fetchRecordsIfPresent(ids, desiredKeys: desiredKeys)
        }
    }

    public func saveRecordRaw(_ record: CKRecord, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await log.track(.saveRecordRaw, requested: 1) { try await inner.saveRecordRaw(record, progress: progress) }
    }

    public func fetchAssetRecordRaw(_ id: CKRecord.ID, assetField: String, to destination: URL,
                                    progress: @escaping @Sendable (Double) -> Void) async throws -> CKRecord {
        try await log.track(.fetchAssetRecordRaw, requested: 1, returned: { _ in 1 }) {
            try await inner.fetchAssetRecordRaw(id, assetField: assetField, to: destination, progress: progress)
        }
    }

    public func deleteRecordsRaw(_ ids: [CKRecord.ID]) async throws {
        try await log.track(.deleteRecordsRaw, requested: ids.count) { try await inner.deleteRecordsRaw(ids) }
    }

    public func sendChanges() async throws {
        let flushed = lock.withLock { () -> Int in
            defer { pendingCount = 0 }
            return pendingCount
        }
        try await log.track(.sendChanges, requested: flushed) { try await inner.sendChanges() }
    }

    public func sendChangesAtomically(saves: [CKRecord.ID], deletes: [CKRecord.ID]) async throws {
        lock.withLock { pendingCount = max(0, pendingCount - saves.count - deletes.count) }
        try await log.track(.sendChangesAtomically, requested: saves.count + deletes.count) {
            try await inner.sendChangesAtomically(saves: saves, deletes: deletes)
        }
    }

    public func cancelOperations() async {
        _ = log.begin(.cancelOperations)
        lock.withLock { pendingCount = 0 }
        await inner.cancelOperations()
    }

    public func resetZoneBootstrap() async {
        _ = log.begin(.resetZoneBootstrap)
        await inner.resetZoneBootstrap()
    }

    public func addPendingRecordZoneChanges(_ changes: [CKSyncEngine.PendingRecordZoneChange]) async {
        _ = log.begin(.addPendingRecordZoneChanges, requested: changes.count)
        lock.withLock { pendingCount += changes.count }
        await inner.addPendingRecordZoneChanges(changes)
    }
}

/// A fixture's startup call never reached the driver in time, so a round counted after it would
/// include startup work.
public struct CloudKitDriverStartupTimeout: Error, Equatable {
    public let method: CloudKitDriverMethod
    public init(method: CloudKitDriverMethod) { self.method = method }
}
