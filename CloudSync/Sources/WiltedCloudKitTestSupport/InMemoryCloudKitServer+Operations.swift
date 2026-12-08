import CloudKit
import Foundation
import WiltedCloudKit

extension InMemoryCloudKitServer {

    func resolveCurrentAccountIdentity() throws -> CloudKitAccountIdentity {
        try throwIfOperationScripted()
        guard let ownerToken else {
            return CloudKitAccountIdentity(currentOwnerToken: nil, hadPreviousOwner: true)
        }
        return CloudKitAccountIdentity(currentOwnerToken: ownerToken, hadPreviousOwner: false)
    }

    func ensureZone(_ zoneID: CKRecordZone.ID) throws {
        try throwIfOperationScripted()
        let owner = try requireSignedInOwner()
        let key = InMemoryZoneKey(zoneID)
        var partition = partitions[owner, default: OwnerPartition()]
        partition.resetZones.remove(key)
        if partition.zones[key] == nil {
            let generation = partition.nextZoneGeneration[key] ?? 1
            partition.nextZoneGeneration[key] = generation + 1
            partition.zones[key] = ZoneState(generation: generation)
        }
        partitions[owner] = partition
    }

    func fetchZoneChanges(
        zoneIDs: Set<CKRecordZone.ID>,
        cursors: [InMemoryZoneKey: InMemoryZoneCursor],
        stateOwnerToken: String?
    ) throws -> InMemoryFetchOutcome {
        try throwIfOperationScripted()
        let owner = try requireSignedInOwner()
        if let stateOwnerToken, stateOwnerToken != owner {
            throw CKError(.changeTokenExpired)
        }
        var partition = partitions[owner, default: OwnerPartition()]
        var modifications: [(UInt64, CKRecord)] = []
        var deletions: [(UInt64, CloudKitRecordDeletion)] = []
        var updatedCursors = cursors

        for zoneID in zoneIDs.sorted(by: { $0.zoneName < $1.zoneName }) {
            let key = InMemoryZoneKey(zoneID)
            if partition.resetZones.contains(key) {
                throw CKError(.zoneNotFound)
            }
            let zone: ZoneState
            if let existing = partition.zones[key] {
                zone = existing
            } else {
                if cursors[key] != nil {
                    throw CKError(.zoneNotFound)
                }
                let generation = partition.nextZoneGeneration[key] ?? 1
                partition.nextZoneGeneration[key] = generation + 1
                let created = ZoneState(generation: generation)
                partition.zones[key] = created
                zone = created
            }
            let cursor = cursors[key]
            if let cursor, cursor.zoneGeneration != zone.generation {
                throw CKError(.changeTokenExpired)
            }
            let floor = cursor?.sequence ?? 0
            for stored in zone.records.values where stored.sequence > floor {
                modifications.append((stored.sequence, InMemoryStampedCKRecord.clone(stored.record)))
            }
            for deleted in zone.deletions.values where deleted.sequence > floor && zone.records[deleted.recordID.recordName] == nil {
                deletions.append((
                    deleted.sequence,
                    CloudKitRecordDeletion(recordID: deleted.recordID, recordType: deleted.recordType)
                ))
            }
            updatedCursors[key] = InMemoryZoneCursor(zoneGeneration: zone.generation, sequence: nextSequence)
        }
        partitions[owner] = partition
        return InMemoryFetchOutcome(
            modifications: modifications.sorted { $0.0 < $1.0 }.map(\.1),
            deletions: deletions.sorted { $0.0 < $1.0 }.map(\.1),
            updatedCursors: updatedCursors,
            ownerToken: owner
        )
    }

    func fetchRecords(_ ids: [CKRecord.ID]) async throws -> [CKRecord] {
        try throwIfOperationScripted()
        guard !ids.isEmpty else { return [] }
        let owner = try requireSignedInOwner()
        var found: [CKRecord] = []
        for id in ids {
            if let scripted = await popRecordFailure(for: id, owner: owner) {
                throw scripted
            }
            let key = InMemoryZoneKey(id.zoneID)
            if partitions[owner]?.resetZones.contains(key) == true {
                throw CKError(.zoneNotFound)
            }
            guard let stored = partitions[owner]?.zones[key]?.records[id.recordName] else {
                throw CKError(.unknownItem)
            }
            found.append(InMemoryStampedCKRecord.clone(stored.record))
        }
        return found
    }

    func fetchRecordsIfPresent(
        _ ids: [CKRecord.ID],
        desiredKeys: [CKRecord.FieldKey]?
    ) async throws -> [CKRecord] {
        try throwIfOperationScripted()
        guard !ids.isEmpty else { return [] }
        let owner = try requireSignedInOwner()
        var found: [CKRecord] = []
        for id in ids {
            if let scripted = await popRecordFailure(for: id, owner: owner) {
                if scripted.code == .unknownItem || scripted.code == .zoneNotFound { continue }
                throw scripted
            }
            let key = InMemoryZoneKey(id.zoneID)
            if partitions[owner]?.resetZones.contains(key) == true {
                continue
            }
            guard let stored = partitions[owner]?.zones[key]?.records[id.recordName] else {
                continue
            }
            found.append(InMemoryStampedCKRecord.clone(stored.record, desiredKeys: desiredKeys))
        }
        if !scriptedFetchHolds.isEmpty { await scriptedFetchHolds.removeFirst()() }
        return found
    }

    func saveRecordRaw(_ record: CKRecord) async throws {
        try throwIfOperationScripted()
        let owner = try requireSignedInOwner()
        if let scripted = await popRecordFailure(for: record.recordID, owner: owner) {
            throw scripted
        }
        var partition = partitions[owner, default: OwnerPartition()]
        var zone = try writableZone(for: record.recordID.zoneID, in: &partition)
        _ = commitSave(record, into: &zone)
        partition.zones[InMemoryZoneKey(record.recordID.zoneID)] = zone
        partitions[owner] = partition
    }

    func fetchAssetRecordRaw(
        _ id: CKRecord.ID,
        assetField: String,
        to destination: URL
    ) async throws -> CKRecord {
        try throwIfOperationScripted()
        let owner = try requireSignedInOwner()
        if let scripted = await popRecordFailure(for: id, owner: owner) {
            throw scripted
        }
        let key = InMemoryZoneKey(id.zoneID)
        if partitions[owner]?.resetZones.contains(key) == true {
            throw CKError(.zoneNotFound)
        }
        guard let stored = partitions[owner]?.zones[key]?.records[id.recordName] else {
            throw CKError(.unknownItem)
        }
        guard let bytes = stored.assetBytes[assetField] else {
            throw CloudKitSyncError.assetUnavailable(id.recordName)
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try bytes.write(to: destination, options: .atomic)
        } catch {
            throw CloudKitSyncError.assetCopyFailed(error.localizedDescription)
        }
        let cloned = InMemoryStampedCKRecord.clone(stored.record)
        cloned[assetField] = CKAsset(fileURL: destination)
        return cloned
    }

    func deleteRecordsRaw(_ ids: [CKRecord.ID]) async throws {
        try throwIfOperationScripted()
        guard !ids.isEmpty else { return }
        let owner = try requireSignedInOwner()
        for id in ids {
            if let scripted = await popRecordFailure(for: id, owner: owner) {
                if scripted.code == .unknownItem || scripted.code == .zoneNotFound {
                    continue
                }
                throw scripted
            }
            let key = InMemoryZoneKey(id.zoneID)
            guard var partition = partitions[owner],
                  !partition.resetZones.contains(key),
                  var zone = partition.zones[key] else {
                continue
            }
            commitDelete(id, from: &zone)
            partition.zones[key] = zone
            partitions[owner] = partition
        }
    }

    func applyNonAtomicSend(saves: [CKRecord], deletes: [CKRecord.ID]) async throws -> InMemorySendOutcome {
        try throwIfOperationScripted()
        let owner = try requireSignedInOwner()
        var outcome = InMemorySendOutcome()

        for record in saves {
            if let scripted = await popRecordFailure(for: record.recordID, owner: owner) {
                outcome.failedSaves.append(CloudKitRecordFailure(record: record, error: scripted))
                continue
            }
            var partition = partitions[owner, default: OwnerPartition()]
            do {
                var zone = try writableZone(for: record.recordID.zoneID, in: &partition)
                if let existing = zone.records[record.recordID.recordName],
                   record.recordChangeTag != existing.record.recordChangeTag {
                    let conflict = conflictError(serverRecord: existing.record)
                    outcome.failedSaves.append(CloudKitRecordFailure(record: record, error: conflict))
                    continue
                }
                let saved = commitSave(record, into: &zone)
                partition.zones[InMemoryZoneKey(record.recordID.zoneID)] = zone
                partitions[owner] = partition
                outcome.saved.append(saved)
            } catch let error as CKError {
                outcome.failedSaves.append(CloudKitRecordFailure(record: record, error: error))
            }
        }

        for id in deletes {
            if let scripted = await popRecordFailure(for: id, owner: owner) {
                outcome.failedDeletes[id] = scripted
                continue
            }
            var partition = partitions[owner, default: OwnerPartition()]
            do {
                var zone = try writableZone(for: id.zoneID, in: &partition)
                guard zone.records[id.recordName] != nil else {
                    outcome.failedDeletes[id] = CKError(.unknownItem)
                    continue
                }
                commitDelete(id, from: &zone)
                partition.zones[InMemoryZoneKey(id.zoneID)] = zone
                partitions[owner] = partition
                outcome.deleted.append(id)
            } catch let error as CKError {
                outcome.failedDeletes[id] = error
            }
        }

        return outcome
    }

    func applyAtomicSend(saves: [CKRecord], deletes: [CKRecord.ID]) async throws -> InMemorySendOutcome {
        try throwIfOperationScripted()
        let owner = try requireSignedInOwner()

        // Evaluate all scripted failures, zone checks, optimistic-concurrency checks and missing
        // deletes first so any single failure rejects the whole batch without mutating state.
        var failing: (id: CKRecord.ID, isDelete: Bool, error: CKError)?

        for record in saves {
            if let scripted = await popRecordFailure(for: record.recordID, owner: owner) {
                failing = (record.recordID, false, scripted)
                break
            }
            let key = InMemoryZoneKey(record.recordID.zoneID)
            if partitions[owner]?.resetZones.contains(key) == true {
                failing = (record.recordID, false, CKError(.zoneNotFound))
                break
            }
            if let existing = partitions[owner]?.zones[key]?.records[record.recordID.recordName],
               record.recordChangeTag != existing.record.recordChangeTag {
                failing = (record.recordID, false, conflictError(serverRecord: existing.record))
                break
            }
        }

        if failing == nil {
            for id in deletes {
                if let scripted = await popRecordFailure(for: id, owner: owner) {
                    failing = (id, true, scripted)
                    break
                }
                let key = InMemoryZoneKey(id.zoneID)
                if partitions[owner]?.resetZones.contains(key) == true {
                    failing = (id, true, CKError(.zoneNotFound))
                    break
                }
                if partitions[owner]?.zones[key]?.records[id.recordName] == nil {
                    failing = (id, true, CKError(.unknownItem))
                    break
                }
            }
        }

        if let failing {
            var outcome = InMemorySendOutcome()
            for record in saves {
                let isPrimary = !failing.isDelete && record.recordID == failing.id
                let error = isPrimary ? failing.error : CKError(.batchRequestFailed)
                outcome.failedSaves.append(CloudKitRecordFailure(record: record, error: error))
            }
            for id in deletes {
                let isPrimary = failing.isDelete && id == failing.id
                outcome.failedDeletes[id] = isPrimary ? failing.error : CKError(.batchRequestFailed)
            }
            return outcome
        }

        var partition = partitions[owner, default: OwnerPartition()]
        var outcome = InMemorySendOutcome()
        for record in saves {
            var zone = try writableZone(for: record.recordID.zoneID, in: &partition)
            let saved = commitSave(record, into: &zone)
            partition.zones[InMemoryZoneKey(record.recordID.zoneID)] = zone
            outcome.saved.append(saved)
        }
        for id in deletes {
            var zone = try writableZone(for: id.zoneID, in: &partition)
            commitDelete(id, from: &zone)
            partition.zones[InMemoryZoneKey(id.zoneID)] = zone
            outcome.deleted.append(id)
        }
        partitions[owner] = partition
        return outcome
    }
}
