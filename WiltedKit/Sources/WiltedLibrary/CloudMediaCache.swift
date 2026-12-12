import Foundation
import WiltedDomain
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct CloudMediaFileIdentity: Equatable, Sendable {
    let path: String
    let device: Int64
    let fileNumber: Int64
    let byteCount: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
}

struct CloudMediaCache: Sendable {
    private let store: CloudCatalogStore

    init(store: CloudCatalogStore) { self.store = store }

    func cached(scope: PreparationAuthorityScope, entryID: ItemID,
                descriptor: CloudRevisionDescriptor) throws -> CloudCachedMedia? {
        let url = try store.mediaURL(entryID: entryID, revisionID: descriptor.revisionID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) }
        catch { throw CloudDeliveryStoreError.fileSystemFailure }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber else {
            throw CloudDeliveryStoreError.fileSystemFailure
        }
        guard size.int64Value == descriptor.byteCount else { return nil }
        let digest: String
        do { digest = try MediaHash.sha256Hex(fileAt: url) }
        catch { throw CloudDeliveryStoreError.fileSystemFailure }
        let revision = try RevisionID.derive(
            podcastDownloadedAudioItemID: entryID, contentHash: "sha256:\(digest)"
        )
        guard digest == descriptor.sha256, revision == descriptor.revisionID else { return nil }
        return CloudCachedMedia(scope: scope, entryID: entryID, descriptor: descriptor, fileURL: url)
    }

    /// Captures file identity for presentation reuse after a prior full hash check.
    /// This metadata is never used as a substitute for the full digest verification.
    func fileIdentity(entryID: ItemID, descriptor: CloudRevisionDescriptor) throws -> CloudMediaFileIdentity? {
        let url = try store.mediaURL(entryID: entryID, revisionID: descriptor.revisionID)
        var status = stat()
        let result = url.path.withCString { lstat($0, &status) }
        guard result == 0 else {
            if errno == ENOENT { return nil }
            throw CloudDeliveryStoreError.fileSystemFailure
        }
        let typeMask = mode_t(S_IFMT)
        let regularFile = mode_t(S_IFREG)
        guard (status.st_mode & typeMask) == regularFile,
              Int64(status.st_size) == descriptor.byteCount else {
            if (status.st_mode & typeMask) != regularFile {
                throw CloudDeliveryStoreError.fileSystemFailure
            }
            return nil
        }
        #if canImport(Darwin)
        let modified = status.st_mtimespec
        let changed = status.st_ctimespec
        #else
        let modified = status.st_mtim
        let changed = status.st_ctim
        #endif
        return CloudMediaFileIdentity(
            path: url.standardizedFileURL.path,
            device: Int64(status.st_dev), fileNumber: Int64(status.st_ino),
            byteCount: Int64(status.st_size),
            modifiedSeconds: Int64(modified.tv_sec), modifiedNanoseconds: Int64(modified.tv_nsec),
            changedSeconds: Int64(changed.tv_sec), changedNanoseconds: Int64(changed.tv_nsec)
        )
    }

    func temporaryURL(entryID: ItemID, revisionID: RevisionID) throws -> URL {
        let directory = try store.mediaDirectory()
        return directory.appendingPathComponent(
            ".partial-\(MediaHash.sha256(text: "\(entryID.rawValue)\n\(revisionID.rawValue)\n\(UUID().uuidString)").dropFirst(MediaHash.prefix.count))"
        )
    }

    func install(temporary: URL, scope: PreparationAuthorityScope, entryID: ItemID,
                 descriptor: CloudRevisionDescriptor) throws -> URL {
        let destination = try store.mediaURL(entryID: entryID, revisionID: descriptor.revisionID)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else {
                    throw CloudDeliveryStoreError.fileSystemFailure
                }
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
                return destination
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
            return destination
        } catch {
            // Another scoped client may have installed the exact target concurrently.
            if FileManager.default.fileExists(atPath: destination.path) {
                if try cached(scope: scope, entryID: entryID, descriptor: descriptor) != nil {
                    try? FileManager.default.removeItem(at: temporary)
                    return destination
                }
            }
            throw CloudDeliveryStoreError.fileSystemFailure
        }
    }
}
