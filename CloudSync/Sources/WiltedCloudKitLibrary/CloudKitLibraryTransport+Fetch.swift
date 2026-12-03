import CloudKit
import Foundation
import WiltedCloudKit
import WiltedLibrary

/// When a confirmed account lookup was taken, so the transport can tell whether it may be reused.
struct OwnerLookupStamp: Equatable {
    let invalidations: UInt64
    let notifications: UInt64
    let at: Date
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
    /// A confirmed lookup is reused until `invalidateOwnerLookup()` runs, so the account is asked
    /// for once and again only after an account event, reset, hold, engine rebuild or account error.
    func observeCurrentOwner(generation: UInt64) async throws {
        guard !quarantined else { throw CloudKitSyncError.quarantined }
        if hasCurrentOwnerLookup, observedOwnerToken != nil {
            guard generation == operationGenerationValue else { throw LibraryTransportError.superseded }
            return
        }
        for _ in 0..<Self.ownerLookupAttempts {
            let epoch = mainEpoch
            let priorOwner = observedOwnerToken
            // Taken before the request: a change announced while it is out makes the answer untrusted.
            let stamp = OwnerLookupStamp(invalidations: ownerLookupInvalidations,
                                         notifications: accountObservation.changeCount, at: clock())
            let identity = try await driver.currentAccountIdentity()
            guard !quarantined, epoch == mainEpoch, generation == operationGenerationValue,
                  priorOwner == observedOwnerToken else { throw LibraryTransportError.superseded }
            guard let identity else { return } // A legacy driver gives no evidence either way.
            // A different owner is acted on (held) whatever arrived meanwhile.
            await handleAccountChange(identity.currentOwnerToken == nil ? .signOut : .signIn, identity)
            guard !quarantined, generation == operationGenerationValue else { throw LibraryTransportError.superseded }
            // A same-owner answer that was out when the account changed may predate the change, so it
            // authorizes nothing: ask again.
            guard stamp.invalidations == ownerLookupInvalidations,
                  stamp.notifications == accountObservation.changeCount else { continue }
            if let token = identity.currentOwnerToken, token == observedOwnerToken { confirmedOwnerLookup = stamp }
            return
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
        let age = clock().timeIntervalSince(stamp.at)
        return age >= 0 && age < Self.ownerLookupLifetime
    }

    static let ownerLookupLifetime: TimeInterval = 15 * 60

    /// The last gate before a write reaches the engine or driver. A verified owner whose lookup has
    /// gone stale (notification, event, age) is looked up again here rather than sent under; a
    /// different account holds the transport and supersedes the write.
    ///
    /// A write admitted with no observed owner (before this launch's first lookup or account event)
    /// is checked too. If that check establishes an owner, the write is superseded before anything
    /// is sent and its retry runs under the owner now known; only a legacy driver that reports no
    /// identity sends with none.
    func confirmOwnerBeforeSend(generation: UInt64, owner: String?) async throws {
        try verifyFetchContext(generation: generation, owner: owner)
        if !hasCurrentOwnerLookup {
            try await observeCurrentOwner(generation: generation)
            if owner == nil, observedOwnerToken != nil { throw LibraryTransportError.superseded }
        }
        // Synchronous from here: callers hand the write to the driver next, with no other suspension.
        try verifyFetchContext(generation: generation, owner: owner)
    }

    /// `confirmOwnerBeforeSend` for a raw driver write that captured no operation context of its own.
    func confirmOwnerForRawWrite() async throws {
        try await confirmOwnerBeforeSend(generation: operationGenerationValue, owner: observedOwnerToken)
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
