import CryptoKit
import Foundation
import SwiftData
import WiltedDomain
import WiltedLibrary

/// A rejected cloud handback never replaces an unrelated Local revision.
public enum CloudPreparationImportError: Error, Equatable, Sendable {
    case staleAuthority
    case missingFeed
    case metadataMismatch
    case invalidMedia
    case newerLocalRevision
}

/// The durable cloud import state for an episode's current ready revision.
public enum CloudPreparationImportState: Equatable, Sendable {
    case none
    case pending
    case verified
}

extension LocalLibraryStore {
    /// The durable import state for the current ready revision, if any.
    public func cloudPreparationImportState(for episodeID: ItemID) throws -> CloudPreparationImportState {
        let context = ModelContext(container)
        let rawID = episodeID.rawValue
        let cloudAttempts = try cloudImportJournalAttemptsByEpisode(in: context)[rawID] ?? []
        guard !cloudAttempts.isEmpty else { return .none }
        guard let ready = try newestReadyRevisionsByItemID(in: context)[rawID] else {
            return cloudAttempts.contains { !$0.unknownCloudImportRevisionIDs.isEmpty } ? .pending : .none
        }
        let localAttempts = try journalAttemptsByEpisode(in: context)[rawID] ?? []
        let hasLocalProducer = Self.attemptProducing(ready.revisionID, in: localAttempts) != nil
        switch Self.cloudImportForReadyRevision(
            episodeID: episodeID, revisionID: ready.revisionID,
            attempts: cloudAttempts, hasLocalProducer: hasLocalProducer
        ) {
        case .none:
            return .none
        case .verified:
            return .verified
        case .hold:
            return .pending
        }
    }

    /// Whether automatic Local preparation must wait for cloud handback.
    public func hasUnresolvedCloudPreparationImport(for episodeID: ItemID) throws -> Bool {
        try cloudPreparationImportState(for: episodeID) == .pending
    }

    /// Writes a durable selector hold while a return is frozen. Until the exact
    /// cached media and local feed metadata reconcile, Local automation must not
    /// start competing work for this episode.
    public func reserveCloudPreparationImport(
        from snapshot: PreparationAuthoritySnapshot,
        entryID: ItemID,
        revisionID: RevisionID?
    ) throws {
        try snapshot.validate()
        let feedID = try ItemID(rawValue: snapshot.scope.feedID)
        guard let authorityEpisode = snapshot.records.first(where: { $0.id == entryID.rawValue })?.episode,
              authorityEpisode.episodeID == entryID.rawValue,
              let journal = try preparationAuthorityJournalStore(for: feedID).load(),
              journal.phase == .applyingLocal, journal.scope == snapshot.scope else {
            throw CloudPreparationImportError.staleAuthority
        }
        let requestID = Self.cloudPendingImportRequestID(entryID, revisionID)
        let status = try PreparationStatus(
            stage: .preparing,
            detail: "Cloud preparation is waiting for matching local feed metadata.",
            cancellable: false,
            emittedAt: Timestamp(Date())
        )
        let recordID = requestID + "|hold"
        let context = ModelContext(container)
        if let existing = try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.PreparationRecord>())
            .first(where: { $0.id == recordID }) {
            guard existing.itemID == entryID.rawValue, existing.requestID == requestID else {
                throw CloudPreparationImportError.staleAuthority
            }
            existing.statusData = try JSONEncoder().encode(status)
            existing.emittedAt = status.emittedAt.date
        } else {
            context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(
                PreparationJournalEntry(id: recordID, itemID: entryID, requestID: requestID, status: status)
            ))
        }
        try context.save()
    }

    /// Imports only an exact, verified ready revision after Local owns the
    /// feed again and its saved RSS row still matches the authority snapshot.
    /// This records cloud provenance without invoking the local preparation
    /// pipeline or synthesizing a listening completion.
    @discardableResult
    public func importVerifiedCloudRevision(
        from authority: PreparationAuthoritySnapshot,
        localScope: PreparationAuthorityScope,
        episode: PodcastEpisode,
        cached: CloudCachedMedia
    ) throws -> Bool {
        try authority.validate()
        guard Self.cloudScope(authority.scope, advancesTo: localScope),
              cached.scope == authority.scope,
              cached.entryID == episode.itemID,
              cached.revisionID.rawValue == authority.records.first(where: { $0.id == episode.itemID.rawValue })?.episode?.preparedRevisionID,
              cached.preparationProvenance?.episodeID == episode.itemID,
              cached.preparationProvenance?.revisionID == cached.revisionID else {
            throw CloudPreparationImportError.staleAuthority
        }
        let authorityFeedID = try ItemID(rawValue: authority.scope.feedID)
        guard try preparationAuthorityJournalStore(for: authorityFeedID).confirmedLocalScope() == localScope else {
            throw CloudPreparationImportError.staleAuthority
        }
        try requirePodcastEpisodeLocalAdmission(episodeID: episode.itemID)
        guard episode.feedID.rawValue == authority.scope.feedID,
              let feed = try podcastFeed(for: episode.feedID),
              feed.canonicalURL == episode.feedURL,
              let identity = authority.records.first(where: { $0.id == episode.itemID.rawValue })?.episode,
              identity.eligibility == .eligible,
              identity.decision != .skip,
              identity.duplicateState != .held,
              identity.fingerprint == MediaHash.sha256(text: PodcastEpisodeIdentityMatcher.normalizedTitle(episode.title)),
              identity.publishedAtMilliseconds == Self.cloudMilliseconds(episode.publishedTime?.date),
              identity.durationMilliseconds == Self.cloudMilliseconds(episode.durationSeconds),
              identity.byteCount == episode.enclosureByteCount else {
            throw CloudPreparationImportError.metadataMismatch
        }
        try Self.verifyCloudMedia(cached)
        if let stored = try podcastEpisode(for: episode.itemID) {
            guard stored.feedID == episode.feedID, stored.feedURL == episode.feedURL,
                  stored.itemID == episode.itemID,
                  PodcastEpisodeIdentityMatcher.normalizedTitle(stored.title)
                    == PodcastEpisodeIdentityMatcher.normalizedTitle(episode.title),
                  Self.cloudMilliseconds(stored.publishedTime?.date) == identity.publishedAtMilliseconds,
                  Self.cloudMilliseconds(stored.durationSeconds) == identity.durationMilliseconds,
                  stored.enclosureByteCount == identity.byteCount else {
                throw CloudPreparationImportError.metadataMismatch
            }
        }

        let preparedAt = Timestamp(Date(timeIntervalSince1970: Double(cached.preparedAtMilliseconds) / 1_000))
        let revision = try AudioRevision(
            itemID: episode.itemID, revisionID: cached.revisionID,
            durationSeconds: Double(cached.durationMilliseconds) / 1_000,
            byteCount: cached.byteCount, contentHash: cached.contentHash,
            mediaType: cached.mediaType, createdAt: preparedAt,
            schemaVersion: LocalLibrarySchemaVersion.current.rawValue
        )
        guard try RevisionID.derive(
            podcastDownloadedAudioItemID: episode.itemID, contentHash: cached.contentHash
        ) == cached.revisionID else { throw CloudPreparationImportError.invalidMedia }

        let current = try readyRevision(for: episode.itemID)
        let mediaURL: URL
        var newlyInstalledMediaURL: URL?
        var importCommitted = false
        defer {
            if !importCommitted, let newlyInstalledMediaURL {
                deleteMediaIfUnreferenced([newlyInstalledMediaURL])
            }
        }
        if let current {
            guard current.revision.revisionID == cached.revisionID else {
                throw CloudPreparationImportError.newerLocalRevision
            }
            guard current.revision.contentHash == revision.contentHash,
                  current.revision.byteCount == revision.byteCount,
                  current.revision.mediaType == revision.mediaType,
                  abs(current.revision.durationSeconds - revision.durationSeconds) < 0.001 else {
                throw CloudPreparationImportError.invalidMedia
            }
            mediaURL = current.mediaURL
            guard try MediaHash.sha256(fileAt: mediaURL) == cached.contentHash else {
                throw CloudPreparationImportError.invalidMedia
            }
        } else {
            let installed = try Self.installCloudMedia(cached, in: mediaDirectory)
            mediaURL = installed.url
            newlyInstalledMediaURL = installed.created ? installed.url : nil
        }
        if try podcastEpisode(for: episode.itemID) == nil {
            try save(episode: episode)
        }

        let provenance = try CloudPreparationProvenance(
            episodeID: episode.itemID, revisionID: cached.revisionID,
            intentID: cached.intentID, policyDigest: cached.policyDigest,
            manifestSHA256: cached.manifestSHA256
        )
        let requestID = try CloudPreparationProvenance.importRequestID(
            episodeID: episode.itemID, revisionID: cached.revisionID, intentID: cached.intentID
        )
        let outcome = PodcastPreparationOutcome(
            episodeID: episode.itemID, revisionID: cached.revisionID,
            policyDigest: cached.policyDigest,
            pipelineFingerprint: cached.pipelineProvenance.runtimeFingerprint,
            semanticVersion: cached.pipelineProvenance.runtime.engineVersion,
            producedAt: preparedAt
        )
        let download = try PodcastDownload(
            episodeID: episode.itemID, status: .completed,
            bytesReceived: cached.byteCount, expectedByteCount: cached.byteCount,
            localURL: mediaURL, contentHash: cached.contentHash, updatedAt: preparedAt
        )
        let terminal = try PreparationStatus(
            stage: .completed, detail: "Prepared audio was verified and imported from cloud.",
            cancellable: false,
            terminalResult: PreparationTerminalResult(outcome: .succeeded, revisionID: cached.revisionID),
            emittedAt: preparedAt, evidence: provenance.makeEvidence()
        )
        let context = ModelContext(container)
        let revisionID = cached.revisionID.rawValue
        let episodeID = episode.itemID.rawValue
        let revisions = try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
        if let existing = revisions.first(where: { $0.id == revisionID }) {
            guard existing.itemID == episodeID,
                  existing.contentHash == cached.contentHash,
                  existing.byteCount == cached.byteCount,
                  existing.mediaURL == mediaURL.absoluteString else {
                throw LocalLibraryStoreError.immutableRevision(cached.revisionID, site: .readyRevision)
            }
        } else {
            context.insert(LocalLibrarySchemaV3Models.RevisionRecord(revision, mediaURL: mediaURL))
        }
        let downloads = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
        if let existing = downloads.first(where: { $0.episodeID == episodeID }) {
            existing.status = download.status.rawValue
            existing.bytesReceived = download.bytesReceived
            existing.expectedByteCount = download.expectedByteCount
            existing.localURL = mediaURL.absoluteString
            existing.contentHash = cached.contentHash
            existing.updatedAt = preparedAt.date
            existing.failureKind = nil
        } else {
            context.insert(LocalLibrarySchemaV10Models.PodcastDownloadRecord(download))
        }
        try upsertPreparationOutcome(outcome, in: context)
        let pendingPrefix = Self.cloudPendingImportPrefix
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.PreparationRecord>(
            predicate: #Predicate { $0.requestID.starts(with: pendingPrefix) }
        )) where CloudPreparationProvenance.importRequestScope(record.requestID)?.episodeID == episode.itemID {
            context.delete(record)
        }
        let recordID = requestID + "|verified"
        let importRecord = PreparationJournalEntry(
            id: recordID, itemID: episode.itemID, requestID: requestID, status: terminal
        )
        let importRecords = try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.PreparationRecord>())
        if let existing = importRecords.first(where: { $0.id == recordID }) {
            existing.statusData = try JSONEncoder().encode(terminal)
            existing.emittedAt = preparedAt.date
        } else {
            context.insert(try LocalLibrarySchemaV3Models.PreparationRecord(importRecord))
        }
        try context.save()
        importCommitted = true
        if !cached.chapters.isEmpty {
            // Audio and its verified journal record are already committed; a
            // sidecar failure must not report that import as a failed audio write.
            do {
                try savePreparedPodcastChapters(cached.chapters, for: episode.itemID, revisionID: cached.revisionID)
            } catch { /* Audio is committed; the next import replay repairs its sidecar. */ }
        }
        return true
    }

    private static let cloudPendingImportPrefix = CloudPreparationProvenance.evidenceKindPrefix + "-pending|"

    private static func cloudPendingImportRequestID(_ itemID: ItemID, _ revisionID: RevisionID?) -> String {
        cloudPendingImportPrefix + itemID.rawValue + (revisionID.map { "|\($0.rawValue)" } ?? "")
    }

    private static func cloudScope(_ previous: PreparationAuthorityScope, advancesTo next: PreparationAuthorityScope) -> Bool {
        previous.ownerID == next.ownerID && previous.projectID == next.projectID
            && previous.producerID == next.producerID && previous.feedID == next.feedID
            && previous.protocolVersion == next.protocolVersion
            && previous.epoch < Int.max && next.epoch == previous.epoch + 1
    }

    private static func cloudMilliseconds(_ date: Date?) -> Int64? {
        guard let date else { return nil }
        let scaled = date.timeIntervalSince1970 * 1_000
        guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else { return nil }
        return Int64(scaled.rounded(.toNearestOrAwayFromZero))
    }

    private static func cloudMilliseconds(_ seconds: Double?) -> Int64? {
        guard let seconds else { return nil }
        let scaled = seconds * 1_000
        guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else { return nil }
        return Int64(scaled.rounded(.toNearestOrAwayFromZero))
    }

    private static func verifyCloudMedia(_ cached: CloudCachedMedia) throws {
        guard cached.fileURL.isFileURL, cached.byteCount > 0,
              cached.mediaType == "audio/mpeg",
              let attributes = try? FileManager.default.attributesOfItem(atPath: cached.fileURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.int64Value == cached.byteCount,
              (try? MediaHash.sha256(fileAt: cached.fileURL)) == cached.contentHash else {
            throw CloudPreparationImportError.invalidMedia
        }
    }

    private static func installCloudMedia(
        _ cached: CloudCachedMedia, in mediaDirectory: URL
    ) throws -> (url: URL, created: Bool) {
        let key = SHA256.hash(data: Data("\(cached.entryID.rawValue)\n\(cached.revisionID.rawValue)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        let directory = mediaDirectory.appendingPathComponent("PodcastAudio", isDirectory: true)
        let destination = directory.appendingPathComponent(key + ".mp3")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber, size.int64Value == cached.byteCount,
                  (try? MediaHash.sha256(fileAt: destination)) == cached.contentHash else {
                throw CloudPreparationImportError.invalidMedia
            }
            return (destination, false)
        }
        let temporary = directory.appendingPathComponent(".cloud-import-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: cached.fileURL, to: temporary)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: temporary.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.int64Value == cached.byteCount,
              (try? MediaHash.sha256(fileAt: temporary)) == cached.contentHash else {
            throw CloudPreparationImportError.invalidMedia
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
        return (destination, true)
    }
}
