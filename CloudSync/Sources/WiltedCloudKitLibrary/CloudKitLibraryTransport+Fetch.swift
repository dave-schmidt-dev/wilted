import CloudKit
import Foundation
import WiltedCloudKit
import WiltedLibrary

/// When a confirmed account lookup was taken, so the transport can tell whether it may be reused.
/// `at` is monotonic and keeps counting while the machine sleeps, so neither sleep nor a wall-clock
/// change can stretch the reuse window.
struct OwnerLookupStamp: Equatable {
    let invalidations: UInt64
    let notifications: UInt64
    let at: ContinuousClock.Instant
}

/// What a write's fresh account lookup established. The submission task re-checks it synchronously,
/// without a request, immediately before handing the write to the engine or driver.
struct SendClearance: Sendable, Equatable {
    let generation: UInt64
    let owner: String?
    let invalidations: UInt64
    let notifications: UInt64
}

/// Engine fetch accumulation and complete-batch admission.
extension CloudKitLibraryTransport {
    public func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        try await CloudKitOperationContext.$caller.withValue(.poll) {
            let wanted = try Self.stateData(token)
            await acquire()
            defer { release() }
            guard !quarantined else { throw CloudKitSyncError.quarantined }
            let generation = operationGenerationValue
            let admittedOwner = observedOwnerToken
            do {
                let rebuildReason: CloudKitEngineRebuildReason?
                if needsFetchRebuild {
                    rebuildReason = .recovery
                } else if wanted != enginePosition {
                    rebuildReason = .tokenMismatch
                } else if wanted == nil && !freshNilDriver {
                    rebuildReason = .nilState
                } else {
                    rebuildReason = nil
                }
                if let rebuildReason {
                    counters.recordEngineRebuild(rebuildReason)
                    try await replaceDriver(state: wanted)
                    try verifyFetchContext(generation: generation, owner: admittedOwner)
                }
                try await observeCurrentOwner(generation: generation)
                let owner = observedOwnerToken
                var fullBootstrap = wanted == nil && freshNilDriver
                let acc: LibraryFetchAccumulator
                do { acc = try await runFetch(on: driver, epoch: mainEpoch) }
                catch where Self.isServerReset(error) {
                    log.notice("Library zone or engine state missing on the server; discarding engine state")
                    try await resetAfterServerReset()
                    try verifyFetchContext(generation: generation, owner: owner)
                    fullBootstrap = freshNilDriver
                    acc = try await runFetch(on: driver, epoch: mainEpoch)
                }
                try await observeCurrentOwner(generation: generation)
                try verifyFetchContext(generation: generation, owner: owner)
                freshNilDriver = false
                if !acc.library.isEmpty, acc.state == nil { throw CloudKitSyncError.stateCorrupt }
                enginePosition = acc.state ?? enginePosition
                provisionalFetchToken = enginePosition.map(Self.token)
                return LibraryChangeBatch(
                    generationID: "\(mapper.zoneID.zoneName):\(resetCount)",
                    changes: acc.library.values.sorted { ($0.version, $0.change.key.description) < ($1.version, $1.change.key.description) },
                    token: provisionalFetchToken ?? token,
                    provenance: owner.map { .init(ownerToken: $0, operationGeneration: generation, isFullBootstrap: fullBootstrap) },
                    observedPublication: acc.publication)
            } catch {
                needsFetchRebuild = true
                freshNilDriver = false
                throw failure(error)
            }
        }
    }

    func runFetch(on target: any CloudKitEngineDriver, epoch: Int) async throws -> LibraryFetchAccumulator {
        let generation = operationGenerationValue
        let owner = observedOwnerToken
        try await target.ensureZone()
        try verifyFetchContext(generation: generation, owner: owner)
        fetchAcc = LibraryFetchAccumulator()
        operation = .fetch
        activeEpoch = epoch
        let caller = CloudKitOperationContext.caller ?? .poll
        defer {
            counters.recordEngineFetch(caller: caller, metrics: fetchAcc.cloudKitMetrics)
            operation = nil
            activeEpoch = -1
        }
        let zones: Set<CKRecordZone.ID> = [mapper.zoneID]
        try await wait { try await target.fetchChanges(zoneIDs: zones) }
        try verifyFetchContext(generation: generation, owner: owner)
        if let error = fetchAcc.error { throw error }
        return fetchAcc
    }

    func ingest(_ records: [CKRecord], _ deletions: [CloudKitRecordDeletion]) {
        fetchAcc.cloudKitMetrics.receivedRecords += records.count
        fetchAcc.cloudKitMetrics.receivedBytes += records.reduce(0) { $0 + estimatedCloudKitRecordBytes($1) }
        fetchAcc.cloudKitMetrics.receivedDeletions += deletions.count
        guard fetchAcc.error == nil else { return }
        for record in records {
            let name = record.recordID.recordName
            do {
                switch try decodeTolerant(record) {
                case let .skipped(type):
                    log.notice("Skipping fetched record of unknown type \(type, privacy: .public)")
                    continue
                case let .library(change):
                    guard let version = LibraryRecordMapper.version(of: record) else {
                        throw LibraryRecordMapperError.missingVersion
                    }
                    serverRecords[name] = record
                    if (fetchAcc.library[change.key]?.version ?? 0) < version {
                        fetchAcc.library[change.key] = VersionedLibraryChange(version: version, change: change)
                    }
                case let .playback(channel, value):
                    serverRecords[name] = record
                    fetchAcc.playback[name] = (channel, ObservedPlayback(record: value, serverModifiedAt: record.modificationDate ?? .distantPast))
                    peers.note(device: value.deviceID, entry: value.entryID)
                case let .intent(value):
                    serverRecords[name] = record
                    fetchAcc.intents[name] = value
                    intentCache[name] = value
                    peers.note(device: value.deviceID)
                case .offer:
                    serverRecords[name] = record
                case .offerIndex:
                    serverRecords[name] = record
                case let .intentIndex(index):
                    serverRecords[name] = record
                    peers.note(device: index.deviceID)
                case let .outcome(outcome):
                    serverRecords[name] = record
                    outcomeCache[name] = outcome
                    peers.note(device: outcome.deviceID)
                case let .outcomeIndex(index):
                    serverRecords[name] = record
                    peers.note(device: index.deviceID)
                case .stats, .bulletins, .deviceLink:
                    serverRecords[name] = record
                case .headlineProjectionIndex, .headlineProjectionPage:
                    serverRecords[name] = record
                case let .deviceDirectory(directory):
                    serverRecords[name] = record
                    directory.devices.forEach { peers.note(device: $0.deviceID) }
                case let .publication(value):
                    if fetchAcc.publication == nil || value.publishedAt > fetchAcc.publication!.publishedAt {
                        fetchAcc.publication = value
                    }
                }
                fetchAcc.cloudKitMetrics.decodedRecords += 1
                fetchAcc.cloudKitMetrics.decodedBytes += estimatedCloudKitRecordBytes(record)
            } catch {
                let libraryTypes: Set<LibraryRecordType> = [.entry, .source, .slot, .listening, .notebookEntry]
                if let type = LibraryRecordType(rawValue: record.recordType), libraryTypes.contains(type) {
                    fetchAcc.error = error
                    return
                }
                log.notice("Ignoring undecodable optional library metadata")
            }
        }
        for deletion in deletions {
            serverRecords[deletion.recordID.recordName] = nil
            if let change = mapper.deletion(recordID: deletion.recordID, recordType: deletion.recordType) {
                fetchAcc.cloudKitMetrics.mappedDeletions += 1
                fetchAcc.library[change.key] = VersionedLibraryChange(version: deletionVersion(change.key, floor: 0), change: change)
            } else {
                log.notice("Ignoring deletion of \(deletion.recordType, privacy: .public) \(deletion.recordID.recordName, privacy: .public)")
            }
        }
    }


    func verifyFetchContext(generation: UInt64, owner: String?) throws {
        guard !quarantined, generation == operationGenerationValue, owner == observedOwnerToken else {
            throw LibraryTransportError.superseded
        }
    }

    /// Checks the actual current account without discovering its name or exposing its record ID.
    /// A legacy driver leaves evidence unknown; failures never clear a held account.
    ///
    /// A confirmed lookup is reused by reads and idle checks (`fresh == false`) until it is
    /// invalidated or ages out. Writes pass `fresh == true` through `confirmOwnerBeforeSend`, so the
    /// cache only ever saves requests on paths that send nothing. Returns the counters taken before
    /// the request that settled the answer, or nil when the cached lookup was reused.
    @discardableResult
    func observeCurrentOwner(generation: UInt64, fresh: Bool = false) async throws -> OwnerLookupStamp? {
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        if !fresh, hasCurrentOwnerLookup, observedOwnerToken != nil {
            guard generation == operationGenerationValue else { throw LibraryTransportError.superseded }
            return nil
        }
        for _ in 0..<Self.ownerLookupAttempts {
            let epoch = mainEpoch
            let priorOwner = observedOwnerToken
            // Taken before the request: a change announced while it is out makes the answer untrusted.
            let stamp = OwnerLookupStamp(invalidations: ownerLookupInvalidations,
                                         notifications: accountObservation.changeCount, at: monotonicNow())
            let identity = try await driver.currentAccountIdentity()
            guard !quarantined, epoch == mainEpoch, generation == operationGenerationValue,
                  priorOwner == observedOwnerToken else { throw LibraryTransportError.superseded }
            guard let identity else { return stamp } // A legacy driver gives no evidence either way.
            // A different owner is acted on (held) whatever arrived meanwhile.
            await handleAccountChange(identity.currentOwnerToken == nil ? .signOut : .signIn, identity)
            guard !quarantined, generation == operationGenerationValue else { throw LibraryTransportError.superseded }
            // A same-owner answer that was out when the account changed may predate the change, so it
            // authorizes nothing: ask again.
            guard stamp.invalidations == ownerLookupInvalidations,
                  stamp.notifications == accountObservation.changeCount else { continue }
            if let token = identity.currentOwnerToken, token == observedOwnerToken { confirmedOwnerLookup = stamp }
            return stamp
        }
        // Still changing after every attempt: nothing is authorized; the caller's next round retries.
        throw LibraryTransportError.superseded
    }

    static let ownerLookupAttempts = 3

    /// Whether the next owner check may reuse the last confirmed lookup: nothing has invalidated it,
    /// no system account notification has arrived since, and it is younger than `ownerLookupLifetime`
    /// (which bounds a missed notification). Read synchronously, so it sees a notification at once.
    var hasCurrentOwnerLookup: Bool {
        guard let stamp = confirmedOwnerLookup, stamp.invalidations == ownerLookupInvalidations,
              stamp.notifications == accountObservation.changeCount else { return false }
        let age = monotonicNow() - stamp.at
        return age >= .zero && age < Self.ownerLookupLifetime
    }

    static let ownerLookupLifetime: Duration = .seconds(15 * 60)

    /// The last gate before a write reaches the engine or driver. It always asks CloudKit, never the
    /// cache, so a write is no less protected than before the cache existed; a different account
    /// holds the transport and supersedes the write.
    ///
    /// A write admitted with no observed owner (before this launch's first lookup or account event)
    /// is checked too. If that check establishes an owner, the write is superseded before anything
    /// is sent and its retry runs under the owner now known; only a legacy driver that reports no
    /// identity sends with none.
    @discardableResult
    func confirmOwnerBeforeSend(generation: UInt64, owner: String?) async throws -> SendClearance {
        try verifyFetchContext(generation: generation, owner: owner)
        guard let stamp = try await observeCurrentOwner(generation: generation, fresh: true) else {
            throw LibraryTransportError.superseded
        }
        if owner == nil, observedOwnerToken != nil { throw LibraryTransportError.superseded }
        try verifyFetchContext(generation: generation, owner: owner)
        return SendClearance(generation: generation, owner: owner,
                             invalidations: stamp.invalidations, notifications: stamp.notifications)
    }

    /// `confirmOwnerBeforeSend` for a raw driver write that captured no operation context of its own.
    @discardableResult
    func confirmOwnerForRawWrite() async throws -> SendClearance {
        try await confirmOwnerBeforeSend(generation: operationGenerationValue, owner: observedOwnerToken)
    }

    /// Synchronous, request-free re-check of a write's clearance: nothing has invalidated the
    /// account answer or announced an account change since the confirming lookup, the transport is
    /// not held, and the operation and owner are unchanged. Run inside the submission task.
    func requireClearance(_ clearance: SendClearance) throws {
        guard !quarantined, clearance.generation == operationGenerationValue, clearance.owner == observedOwnerToken,
              clearance.invalidations == ownerLookupInvalidations,
              clearance.notifications == accountObservation.changeCount else {
            throw LibraryTransportError.superseded
        }
    }

    func invalidateOwnerLookup() {
        ownerLookupInvalidations &+= 1
        confirmedOwnerLookup = nil
    }

    /// CloudKit errors that mean the signed-in account is missing or not usable right now.
    static func isAccountError(_ error: Error) -> Bool {
        let accountCodes: Set<Int> = [CKError.Code.notAuthenticated.rawValue,
                                      CKError.Code.accountTemporarilyUnavailable.rawValue]
        if let code = (error as? CKError)?.code { return accountCodes.contains(code.rawValue) }
        if case let .cloudKit(code, _)? = error as? CloudKitSyncError { return accountCodes.contains(code) }
        return false
    }
}
