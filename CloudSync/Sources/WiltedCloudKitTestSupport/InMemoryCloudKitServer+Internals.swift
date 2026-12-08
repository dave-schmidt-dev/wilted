import CloudKit
import Foundation
import WiltedCloudKit

extension InMemoryCloudKitServer {

    func requireSignedInOwner() throws -> String {
        guard let ownerToken else { throw CKError(.notAuthenticated) }
        return ownerToken
    }

    func throwIfOperationScripted() throws {
        guard !scriptedOperationFailures.isEmpty else { return }
        let failure = scriptedOperationFailures.removeFirst()
        throw makeCKError(code: failure.code, retryAfterSeconds: failure.retryAfterSeconds, serverRecord: nil)
    }

    func popRecordFailure(for id: CKRecord.ID, owner: String) async -> CKError? {
        guard var queue = scriptedRecordFailures[id], !queue.isEmpty else { return nil }
        let scripted = queue.removeFirst()
        if queue.isEmpty {
            scriptedRecordFailures.removeValue(forKey: id)
        } else {
            scriptedRecordFailures[id] = queue
        }
        await scripted.beforeFailing?()
        let currentOwner = ownerToken ?? owner
        let serverRecord: CKRecord?
        if scripted.code == .serverRecordChanged,
           let stored = partitions[currentOwner]?.zones[InMemoryZoneKey(id.zoneID)]?.records[id.recordName] {
            serverRecord = InMemoryStampedCKRecord.clone(stored.record)
        } else {
            serverRecord = nil
        }
        return makeCKError(
            code: scripted.code,
            retryAfterSeconds: scripted.retryAfterSeconds,
            serverRecord: serverRecord
        )
    }

    func writableZone(
        for zoneID: CKRecordZone.ID,
        in partition: inout OwnerPartition
    ) throws -> ZoneState {
        let key = InMemoryZoneKey(zoneID)
        if partition.resetZones.contains(key) {
            throw CKError(.zoneNotFound)
        }
        if let existing = partition.zones[key] {
            return existing
        }
        let generation = partition.nextZoneGeneration[key] ?? 1
        partition.nextZoneGeneration[key] = generation + 1
        let created = ZoneState(generation: generation)
        partition.zones[key] = created
        return created
    }

    func commitSave(_ record: CKRecord, into zone: inout ZoneState) -> CKRecord {
        nextTagCounter &+= 1
        nextSequence &+= 1
        nextTimestampSeconds += 1
        let tag = "etag-\(nextTagCounter)"
        let modifiedAt = Date(timeIntervalSince1970: nextTimestampSeconds)
        let priorAssets = zone.records[record.recordID.recordName]?.assetBytes ?? [:]
        var capturedAssets: [String: Data] = [:]
        for key in record.allKeys() {
            if let asset = record[key] as? CKAsset {
                if let url = asset.fileURL, let bytes = try? Data(contentsOf: url) {
                    capturedAssets[key] = bytes
                } else if let retained = priorAssets[key] {
                    capturedAssets[key] = retained
                }
            }
        }
        let storedCopy = InMemoryStampedCKRecord.clone(
            record,
            changeTag: tag,
            modificationDate: modifiedAt
        )
        zone.records[record.recordID.recordName] = StoredRecord(
            record: storedCopy,
            assetBytes: capturedAssets,
            sequence: nextSequence
        )
        zone.deletions.removeValue(forKey: record.recordID.recordName)
        return InMemoryStampedCKRecord.clone(storedCopy)
    }

    func commitDelete(_ id: CKRecord.ID, from zone: inout ZoneState) {
        guard let removed = zone.records.removeValue(forKey: id.recordName) else { return }
        nextSequence &+= 1
        zone.deletions[id.recordName] = DeletedRecord(
            recordID: id,
            recordType: removed.record.recordType,
            sequence: nextSequence
        )
    }

    func conflictError(serverRecord: CKRecord) -> CKError {
        makeCKError(
            code: .serverRecordChanged,
            retryAfterSeconds: nil,
            serverRecord: InMemoryStampedCKRecord.clone(serverRecord)
        )
    }

    func makeCKError(
        code: CKError.Code,
        retryAfterSeconds: TimeInterval?,
        serverRecord: CKRecord?
    ) -> CKError {
        var userInfo: [String: Any] = [:]
        if let retryAfterSeconds {
            userInfo[CKErrorRetryAfterKey] = retryAfterSeconds
        }
        if let serverRecord {
            userInfo[CKRecordChangedErrorServerRecordKey] = serverRecord
        }
        return CKError(code, userInfo: userInfo)
    }
}
