import Foundation
import WiltedDomain

/// A verified server catalog row bound to one stable podcast item identity.
public struct CloudCatalogItem: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case ready, present, held, completed, removed
    }

    public let entryID: ItemID
    public let serverSequence: Int64
    public let title: String?
    public let publishedAtMilliseconds: Int64?
    /// Source duration from the publisher catalog, in milliseconds.
    public let durationMilliseconds: Int64?
    public let sourceByteCount: Int64?
    public let decision: String?
    public let eligibility: String?
    public let duplicateState: String?
    public let duplicateMembers: [ItemID]
    public let state: State
    public let isTombstone: Bool
    public let tombstoneReason: String?
    public let revision: CloudRevisionDescriptor?

    public var revisionID: RevisionID? { revision?.revisionID }
    public var chapters: [PodcastChapterMark] { revision?.chapters ?? [] }
    public var preparationProvenance: CloudPreparationProvenance? {
        guard let revision else { return nil }
        return try? CloudPreparationProvenance(
            episodeID: entryID, revisionID: revision.revisionID,
            intentID: revision.intentID, policyDigest: revision.policyDigest,
            manifestSHA256: revision.manifestSHA256
        )
    }

    public var preparedChapters: LibraryPodcastChapters? {
        guard let revision, !revision.chapters.isEmpty else { return nil }
        return try? LibraryPodcastChapters(entryID: entryID, revisionID: revision.revisionID,
                                           chapters: revision.chapters)
    }

    /// A ready cloud revision projected through the existing shared media-offer contract.
    public var mediaOffer: LibraryMediaOffer? {
        guard let revision else { return .notReady(entryID: entryID) }
        let preparedAt = Timestamp(Date(timeIntervalSince1970:
            TimeInterval(revision.preparedAtMilliseconds) / 1_000))
        return try? LibraryMediaOffer(
            entryID: entryID, revisionID: revision.revisionID,
            contentHash: "sha256:\(revision.sha256)", byteCount: revision.byteCount,
            mediaType: revision.mediaType,
            durationSeconds: TimeInterval(revision.durationMilliseconds) / 1_000,
            state: .ready, preparation: LibraryMediaPreparation(preparedAt: preparedAt)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case episodeID, serverSequence, title, publishedAtMilliseconds, durationMilliseconds, byteCount
        case decision, eligibility, duplicateState, duplicateMembers, state, tombstone, reason, revision
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let entryID = try ItemID(rawValue: values.decode(String.self, forKey: .episodeID))
        let sequence = try values.decode(Int64.self, forKey: .serverSequence)
        let state = try values.decode(State.self, forKey: .state)
        let tombstone = try values.decode(Bool.self, forKey: .tombstone)
        let revision = try values.decodeIfPresent(CloudRevisionDescriptor.self, forKey: .revision)
        let title = try values.decodeIfPresent(String.self, forKey: .title)
        let published = try values.decodeIfPresent(Int64.self, forKey: .publishedAtMilliseconds)
        let duration = try values.decodeIfPresent(Int64.self, forKey: .durationMilliseconds)
        let byteCount = try values.decodeIfPresent(Int64.self, forKey: .byteCount)
        let duplicateMembers = try values.decodeIfPresent([String].self, forKey: .duplicateMembers) ?? []
        let parsedMembers = try duplicateMembers.map { try ItemID(rawValue: $0) }
        guard sequence >= 0,
              tombstone == (state == .completed || state == .removed),
              (state == .ready) == (revision != nil),
              title.map({ $0.count <= 1_024 && (!$0.isEmpty || state != .ready) })
                ?? (tombstone || state != .ready),
              duration.map({ $0 > 0 }) ?? true,
              byteCount.map({ $0 >= 0 }) ?? true,
              parsedMembers.count <= 10_000 else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "invalid cloud catalog row"))
        }
        if let revision {
            guard (try? CloudPreparationProvenance(
                episodeID: entryID, revisionID: revision.revisionID,
                intentID: revision.intentID, policyDigest: revision.policyDigest,
                manifestSHA256: revision.manifestSHA256
            )) != nil else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                    debugDescription: "cloud provenance does not match catalog identity"))
            }
            guard let derived = try? RevisionID.derive(
                podcastDownloadedAudioItemID: entryID, contentHash: "sha256:\(revision.sha256)"
            ), derived == revision.revisionID else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                    debugDescription: "cloud revision does not match its content hash"))
            }
        }
        self.entryID = entryID
        self.serverSequence = sequence
        self.title = title
        self.publishedAtMilliseconds = published
        self.durationMilliseconds = duration
        self.sourceByteCount = byteCount
        self.decision = try values.decodeIfPresent(String.self, forKey: .decision)
        self.eligibility = try values.decodeIfPresent(String.self, forKey: .eligibility)
        self.duplicateState = try values.decodeIfPresent(String.self, forKey: .duplicateState)
        self.duplicateMembers = parsedMembers
        self.state = state
        self.isTombstone = tombstone
        self.tombstoneReason = try values.decodeIfPresent(String.self, forKey: .reason)
        self.revision = revision
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(entryID.rawValue, forKey: .episodeID)
        try values.encode(serverSequence, forKey: .serverSequence)
        try values.encodeIfPresent(title, forKey: .title)
        try values.encodeIfPresent(publishedAtMilliseconds, forKey: .publishedAtMilliseconds)
        try values.encodeIfPresent(durationMilliseconds, forKey: .durationMilliseconds)
        try values.encodeIfPresent(sourceByteCount, forKey: .byteCount)
        try values.encodeIfPresent(decision, forKey: .decision)
        try values.encodeIfPresent(eligibility, forKey: .eligibility)
        try values.encodeIfPresent(duplicateState, forKey: .duplicateState)
        try values.encode(duplicateMembers.map(\.rawValue), forKey: .duplicateMembers)
        try values.encode(state, forKey: .state)
        try values.encode(isTombstone, forKey: .tombstone)
        try values.encodeIfPresent(tombstoneReason, forKey: .reason)
        try values.encodeIfPresent(revision, forKey: .revision)
    }
}

/// Immutable media metadata and preparation identity for one ready row.
public struct CloudRevisionDescriptor: Codable, Equatable, Sendable {
    public let revisionID: RevisionID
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

    private enum CodingKeys: String, CodingKey {
        case revisionID, manifestSHA256, sha256, byteCount, mediaType, durationMilliseconds
        case generation, etag, intentID, policyDigest, preparedAtMilliseconds, chapters, provenance
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let revisionID = try RevisionID(rawValue: values.decode(String.self, forKey: .revisionID))
        let manifest = try values.decode(String.self, forKey: .manifestSHA256)
        let hash = try values.decode(String.self, forKey: .sha256)
        let byteCount = try values.decode(Int64.self, forKey: .byteCount)
        let mediaType = try values.decode(String.self, forKey: .mediaType)
        let duration = try values.decode(Int64.self, forKey: .durationMilliseconds)
        let generation = try values.decode(Int64.self, forKey: .generation)
        let etag = try values.decode(String.self, forKey: .etag)
        let intentID = try values.decode(String.self, forKey: .intentID)
        let policyDigest = try values.decode(String.self, forKey: .policyDigest)
        let preparedAt = try values.decode(Int64.self, forKey: .preparedAtMilliseconds)
        let chapters = try values.decode([PodcastChapterMark].self, forKey: .chapters)
        let provenance = try values.decode(CloudPipelineProvenance.self, forKey: .provenance)
        guard Self.isDigest(manifest), Self.isDigest(hash), byteCount > 0,
              byteCount <= 250 * 1_024 * 1_024, mediaType == "audio/mpeg",
              duration > 0, generation >= 0, Self.isSafeETag(etag), preparedAt >= 0,
              !intentID.isEmpty, intentID.utf8.count <= 256,
              !policyDigest.isEmpty, policyDigest.utf8.count <= 256,
              provenance.runtimeFingerprint.range(of: #"^sha256:[0-9a-f]{64}$"#,
                                                  options: .regularExpression) != nil,
              !provenance.policyVersion.isEmpty, !provenance.labelProvider.isEmpty,
              !provenance.labelModel.isEmpty,
              etag == "\"sha256-\(hash)-\(generation)\"",
              chapters.count <= LibraryPodcastChapters.maximumChapters,
              chapters.allSatisfy({ $0.startSeconds.isFinite && $0.startSeconds >= 0
                  && $0.startSeconds < TimeInterval(duration) / 1_000
                  && !$0.title.isEmpty && $0.title.count <= LibraryPodcastChapters.maximumTitleCharacters }),
              zip(chapters, chapters.dropFirst()).allSatisfy({ $0.startSeconds <= $1.startSeconds }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "invalid cloud revision descriptor"))
        }
        self.revisionID = revisionID
        self.manifestSHA256 = manifest
        self.sha256 = hash
        self.byteCount = byteCount
        self.mediaType = mediaType
        self.durationMilliseconds = duration
        self.generation = generation
        self.etag = etag
        self.intentID = intentID
        self.policyDigest = policyDigest
        self.preparedAtMilliseconds = preparedAt
        self.chapters = chapters
        self.pipelineProvenance = provenance
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(revisionID.rawValue, forKey: .revisionID)
        try values.encode(manifestSHA256, forKey: .manifestSHA256)
        try values.encode(sha256, forKey: .sha256)
        try values.encode(byteCount, forKey: .byteCount)
        try values.encode(mediaType, forKey: .mediaType)
        try values.encode(durationMilliseconds, forKey: .durationMilliseconds)
        try values.encode(generation, forKey: .generation)
        try values.encode(etag, forKey: .etag)
        try values.encode(intentID, forKey: .intentID)
        try values.encode(policyDigest, forKey: .policyDigest)
        try values.encode(preparedAtMilliseconds, forKey: .preparedAtMilliseconds)
        try values.encode(chapters, forKey: .chapters)
        try values.encode(pipelineProvenance, forKey: .provenance)
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func isSafeETag(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 160
            && value.utf8.allSatisfy { (0x21...0x7e).contains($0) }
    }
}

/// Runtime and labeller provenance copied from the validated immutable manifest.
public struct CloudPipelineProvenance: Codable, Equatable, Sendable {
    public let runtime: CloudRuntimeProvenance
    public let runtimeFingerprint: String
    public let policyVersion: String
    public let labelProvider: String
    public let labelModel: String
}

public struct CloudRuntimeProvenance: Codable, Equatable, Sendable {
    public let engineVersion: String
    public let architecture: String
    public let pythonVersion: String
    public let sherpaOnnxVersion: String
    public let numpyVersion: String
    public let ffmpegVersion: String
    public let modelID: String
    public let modelRevision: String
    public let modelSHA256: [String: String]
    public let promptVersion: String
}

/// A page from the ordered, owner-scoped supplemental catalog.
public struct CloudCatalogPage: Decodable, Equatable, Sendable {
    public let resetRequired: Bool
    public let snapshotSequence: Int64?
    public let nextCursor: Int64?
    public let nextEpisodeID: String?
    public let complete: Bool
    public let episodes: [CloudCatalogItem]
    public let changes: [CloudCatalogItem]

    public var items: [CloudCatalogItem] { resetRequired ? episodes : changes }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion, resetRequired, snapshotSequence, nextCursor, nextEpisodeID, complete, episodes, changes
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .protocolVersion)
        let reset = try values.decode(Bool.self, forKey: .resetRequired)
        let snapshot = try values.decodeIfPresent(Int64.self, forKey: .snapshotSequence)
        let cursor = try values.decodeIfPresent(Int64.self, forKey: .nextCursor)
        let nextID = try values.decodeIfPresent(String.self, forKey: .nextEpisodeID)
        let complete = try values.decode(Bool.self, forKey: .complete)
        let episodes = try values.decodeIfPresent([CloudCatalogItem].self, forKey: .episodes) ?? []
        let changes = try values.decodeIfPresent([CloudCatalogItem].self, forKey: .changes) ?? []
        let validReset = reset && snapshot.map({ $0 >= 0 }) == true && changes.isEmpty
            && (complete ? cursor == snapshot && nextID == nil : cursor == nil && nextID != nil)
        let validDelta = !reset && snapshot == nil && nextID == nil && episodes.isEmpty
            && cursor.map({ $0 >= 0 }) == true
        guard version == PreparationAuthorityScope.currentProtocolVersion,
              reset ? validReset : validDelta,
              complete || !(reset ? episodes : changes).isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "invalid cloud catalog page"))
        }
        self.resetRequired = reset
        self.snapshotSequence = snapshot
        self.nextCursor = cursor
        self.nextEpisodeID = nextID
        self.complete = complete
        self.episodes = episodes
        self.changes = changes
    }
}

/// Durable catalog cursor used to resume deltas after a relaunch.
public struct CloudCatalogCursor: Codable, Equatable, Sendable {
    public let afterSequence: Int64
    public init(afterSequence: Int64 = 0) { self.afterSequence = max(0, afterSequence) }
}

/// The retained catalog projection after a successful refresh or relaunch.
public struct CloudCatalogSnapshot: Codable, Equatable, Sendable {
    public let scope: PreparationAuthorityScope
    public let entries: [CloudCatalogItem]
    public let cursor: CloudCatalogCursor
    /// True when the most recent successful refresh replaced the projection with a pinned reset.
    public let resetRequired: Bool

    public var feedID: ItemID? { try? ItemID(rawValue: scope.feedID) }
    public var orderedEntries: [CloudCatalogItem] {
        entries.sorted {
            $0.serverSequence == $1.serverSequence
                ? $0.entryID.rawValue < $1.entryID.rawValue
                : $0.serverSequence < $1.serverSequence
        }
    }

    /// Folds durable listener results and pending actions over this exact catalog projection.
    /// Receipts are ordered by server sequence; pending outbox rows keep their enqueue order.
    public func hiddenEntryIDs(receipts: [CloudIntentReceipt],
                               pending: [CloudListenerIntent]) -> Set<ItemID> {
        let byID = Dictionary(entries.map { ($0.entryID, $0) },
                              uniquingKeysWith: { first, _ in first })
        let tombstones = Set(entries.filter(\.isTombstone).map(\.entryID))
        var hidden = tombstones
        var completed = Set(entries.filter { $0.state == .completed }.map(\.entryID))

        for receipt in receipts.sorted(by: { $0.serverSequence < $1.serverSequence }) {
            guard let entry = byID[receipt.entryID], !entry.isTombstone,
                  entry.revisionID == receipt.revisionID else { continue }
            if receipt.resultCode == "already_completed" {
                completed.insert(receipt.entryID)
                hidden.insert(receipt.entryID)
                continue
            }
            guard !completed.contains(receipt.entryID) else { continue }
            switch receipt.resultCode {
            case "accepted", "queued":
                switch receipt.kind {
                case .completed:
                    completed.insert(receipt.entryID)
                    hidden.insert(receipt.entryID)
                case .removed:
                    hidden.insert(receipt.entryID)
                case .restore:
                    hidden.remove(receipt.entryID)
                }
            case "already_visible":
                if receipt.kind == .restore { hidden.remove(receipt.entryID) }
            default:
                break
            }
        }

        for intent in pending {
            guard let entry = byID[intent.entryID], !entry.isTombstone,
                  entry.revisionID == intent.revisionID,
                  !completed.contains(intent.entryID) else { continue }
            switch intent.kind {
            case .completed:
                completed.insert(intent.entryID)
                hidden.insert(intent.entryID)
            case .removed:
                hidden.insert(intent.entryID)
            case .restore:
                hidden.remove(intent.entryID)
            }
        }
        return hidden.union(tombstones)
    }

    public init(scope: PreparationAuthorityScope, entries: [CloudCatalogItem],
                cursor: CloudCatalogCursor, resetRequired: Bool) {
        self.scope = scope
        self.entries = entries
        self.cursor = cursor
        self.resetRequired = resetRequired
    }
}

public extension PreparationAuthorityScope {
    /// Stable non-sensitive key for a local cache rooted at this immutable owner/feed epoch.
    var cloudCacheScopeKey: String {
        let material = [ownerID, projectID, producerID, feedID, String(epoch)].joined(separator: "\n")
        return String(MediaHash.sha256(text: material).dropFirst(MediaHash.prefix.count))
    }
}
