import CloudKit
import Foundation

/// `CKRecord` subclass carrying server-assigned `recordChangeTag` and `modificationDate` values
/// across `NSCopying` (`LibraryRecordMapper` updates copy `existing` before mutating payload bytes).
final class InMemoryStampedCKRecord: CKRecord, @unchecked Sendable {
    var storedChangeTag: String?
    var storedModificationDate: Date?

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override var recordChangeTag: String? { storedChangeTag }
    override var modificationDate: Date? { storedModificationDate }
    override var classForCoder: AnyClass { CKRecord.self }
    override var classForKeyedArchiver: AnyClass? { CKRecord.self }

    override func copy(with zone: NSZone? = nil) -> Any {
        Self.clone(self, changeTag: storedChangeTag, modificationDate: storedModificationDate)
    }

    static func clone(
        _ source: CKRecord,
        changeTag: String? = nil,
        modificationDate: Date? = nil,
        desiredKeys: [CKRecord.FieldKey]? = nil
    ) -> CKRecord {
        let resolvedTag = changeTag ?? source.recordChangeTag
        let resolvedDate = modificationDate ?? source.modificationDate
        let allowedKeys = desiredKeys.map(Set.init)

        guard resolvedTag != nil || resolvedDate != nil else {
            let plain = CKRecord(recordType: source.recordType, recordID: source.recordID)
            copyFields(from: source, to: plain, allowedKeys: allowedKeys)
            return plain
        }

        let blank = CKRecord(recordType: source.recordType, recordID: source.recordID)
        do {
            let data = try NSKeyedArchiver.archivedData(
                withRootObject: blank,
                requiringSecureCoding: true
            )
            let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
            unarchiver.requiresSecureCoding = false
            unarchiver.setClass(InMemoryStampedCKRecord.self, forClassName: "CKRecord")
            if let stamped = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? InMemoryStampedCKRecord {
                stamped.storedChangeTag = resolvedTag
                stamped.storedModificationDate = resolvedDate
                copyFields(from: source, to: stamped, allowedKeys: allowedKeys)
                return stamped
            }
        } catch {}

        copyFields(from: source, to: blank, allowedKeys: allowedKeys)
        return blank
    }

    private static func copyFields(
        from source: CKRecord,
        to target: CKRecord,
        allowedKeys: Set<CKRecord.FieldKey>?
    ) {
        for key in source.allKeys() {
            if let allowedKeys, !allowedKeys.contains(key) { continue }
            guard let value = source[key] else { continue }
            if let data = value as? Data {
                target[key] = Data(data) as CKRecordValue
            } else if let asset = value as? CKAsset {
                if let url = asset.fileURL, FileManager.default.fileExists(atPath: url.path) {
                    target[key] = CKAsset(fileURL: url)
                } else {
                    target[key] = asset
                }
            } else if let copying = value as? NSCopying,
                      let copied = copying.copy(with: nil) as? CKRecordValue {
                target[key] = copied
            } else {
                target[key] = value
            }
        }
    }
}
