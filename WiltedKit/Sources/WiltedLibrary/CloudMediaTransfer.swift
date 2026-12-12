import CryptoKit
import Foundation
import WiltedDomain

struct CloudMediaTransfer: Sendable {
    static let chunkSize: Int64 = 1_048_576
    private let client: CloudLibraryClient
    private let cache: CloudMediaCache

    init(client: CloudLibraryClient, cache: CloudMediaCache) {
        self.client = client
        self.cache = cache
    }

    func download(scope: PreparationAuthorityScope, entryID: ItemID,
                  descriptor: CloudRevisionDescriptor,
                  progress: (@Sendable (CloudMediaTransferProgress) -> Void)?,
                  isCurrent: @escaping @Sendable () async -> Bool,
                  install: @escaping @Sendable (URL) async throws -> URL) async throws -> CloudCachedMedia {
        if let cached = try cache.cached(scope: scope, entryID: entryID, descriptor: descriptor) {
            return cached
        }
        let temporary = try cache.temporaryURL(entryID: entryID, revisionID: descriptor.revisionID)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw CloudDeliveryStoreError.fileSystemFailure
        }
        var keepTemporary = true
        defer {
            if keepTemporary { try? FileManager.default.removeItem(at: temporary) }
        }

        let file: FileHandle
        do { file = try FileHandle(forWritingTo: temporary) }
        catch { throw CloudDeliveryStoreError.fileSystemFailure }
        defer { try? file.close() }

        var hasher = SHA256()
        var received: Int64 = 0
        var identityRefreshUsed = false
        while received < descriptor.byteCount {
            try Task.checkCancellation()
            guard await isCurrent() else { throw CloudMediaError.staleRevision }
            let end = min(received + Self.chunkSize - 1, descriptor.byteCount - 1)
            let chunk = try await client.mediaRange(scope: scope, entryID: entryID,
                descriptor: descriptor, start: received, end: end,
                allowIdentityRefresh: !identityRefreshUsed)
            identityRefreshUsed = identityRefreshUsed || chunk.identityRefreshUsed
            let bytes = chunk.data
            guard Int64(bytes.count) == end - received + 1 else {
                throw CloudMediaError.invalidRangeResponse
            }
            try file.write(contentsOf: bytes)
            hasher.update(data: bytes)
            received += Int64(bytes.count)
            progress?(CloudMediaTransferProgress(receivedBytes: received, totalBytes: descriptor.byteCount))
        }
        try Task.checkCancellation()
        guard await isCurrent() else { throw CloudMediaError.staleRevision }
        do { try file.synchronize() }
        catch { throw CloudDeliveryStoreError.fileSystemFailure }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard received == descriptor.byteCount else {
            throw CloudMediaError.byteCountMismatch(expected: descriptor.byteCount, actual: received)
        }
        guard digest == descriptor.sha256 else { throw CloudMediaError.hashMismatch }
        let derivedRevision = try RevisionID.derive(
            podcastDownloadedAudioItemID: entryID, contentHash: "sha256:\(digest)"
        )
        guard derivedRevision == descriptor.revisionID else { throw CloudMediaError.hashMismatch }
        try Task.checkCancellation()
        guard await isCurrent() else { throw CloudMediaError.staleRevision }
        try file.close()
        let installed = try await install(temporary)
        keepTemporary = false
        return CloudCachedMedia(scope: scope, entryID: entryID, descriptor: descriptor, fileURL: installed)
    }
}
