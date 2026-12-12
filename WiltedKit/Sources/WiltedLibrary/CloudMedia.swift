import Foundation
import WiltedDomain

/// Fully verified immutable audio installed in the scoped local cache.
public struct CloudCachedMedia: Equatable, Sendable {
    public let scope: PreparationAuthorityScope
    public let entryID: ItemID
    public let revisionID: RevisionID
    public let fileURL: URL
    public let manifestSHA256: String
    public let sha256: String
    public let byteCount: Int64
    public let mediaType: String
    public let durationMilliseconds: Int64
    public let generation: Int64
    public let etag: String
    public let intentID: String
    public let policyDigest: String
    public let preparedAtMilliseconds: Int64
    public let chapters: [PodcastChapterMark]
    public let pipelineProvenance: CloudPipelineProvenance

    public var contentHash: String { "sha256:\(sha256)" }

    public var preparationProvenance: CloudPreparationProvenance? {
        try? CloudPreparationProvenance(
            episodeID: entryID, revisionID: revisionID, intentID: intentID,
            policyDigest: policyDigest, manifestSHA256: manifestSHA256
        )
    }

    public var preparedChapters: LibraryPodcastChapters? {
        guard !chapters.isEmpty else { return nil }
        return try? LibraryPodcastChapters(entryID: entryID, revisionID: revisionID, chapters: chapters)
    }

    public var mediaOffer: LibraryMediaOffer? {
        let timestamp = Timestamp(Date(timeIntervalSince1970: TimeInterval(preparedAtMilliseconds) / 1_000))
        return try? LibraryMediaOffer(
            entryID: entryID, revisionID: revisionID, contentHash: contentHash,
            byteCount: byteCount, mediaType: mediaType,
            durationSeconds: TimeInterval(durationMilliseconds) / 1_000,
            state: .ready, preparation: LibraryMediaPreparation(preparedAt: timestamp)
        )
    }

    init(scope: PreparationAuthorityScope, entryID: ItemID, descriptor: CloudRevisionDescriptor,
         fileURL: URL) {
        self.scope = scope
        self.entryID = entryID
        self.revisionID = descriptor.revisionID
        self.fileURL = fileURL
        self.manifestSHA256 = descriptor.manifestSHA256
        self.sha256 = descriptor.sha256
        self.byteCount = descriptor.byteCount
        self.mediaType = descriptor.mediaType
        self.durationMilliseconds = descriptor.durationMilliseconds
        self.generation = descriptor.generation
        self.etag = descriptor.etag
        self.intentID = descriptor.intentID
        self.policyDigest = descriptor.policyDigest
        self.preparedAtMilliseconds = descriptor.preparedAtMilliseconds
        self.chapters = descriptor.chapters
        self.pipelineProvenance = descriptor.pipelineProvenance
    }
}

/// Byte progress for an explicitly requested on-demand transfer.
public struct CloudMediaTransferProgress: Equatable, Sendable {
    public let receivedBytes: Int64
    public let totalBytes: Int64

    public init(receivedBytes: Int64, totalBytes: Int64) {
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
    }
}

/// Safe, typed failures from a catalog revision transfer.
public enum CloudMediaError: Error, Equatable, Sendable {
    case missingCatalogRevision
    case invalidDescriptor
    case invalidRangeResponse
    case staleRevision
    case byteCountMismatch(expected: Int64, actual: Int64)
    case hashMismatch
    case fileSystemFailure
}

public struct CloudMediaRangeResponse: Sendable {
    public let data: Data
    public let identityRefreshUsed: Bool

    init(data: Data, identityRefreshUsed: Bool) {
        self.data = data
        self.identityRefreshUsed = identityRefreshUsed
    }
}
