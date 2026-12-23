import CryptoKit
import Foundation
import SwiftData
import WiltedDomain

/// Why a media sweep stopped before deleting anything: the store and the disk
/// disagreed about where media lives, and resolving that by deleting is how a
/// whole library disappears.
public enum MediaSweepSkip: Equatable, Sendable {
    /// At least one stored media path is a file URL outside the library
    /// directory, so the store describes a different location than this disk
    /// and nothing under the walked directories is safe to reclaim.
    case storedPathOutsideLibrary(count: Int)
    /// The walk found regular files and not one of them is named by any
    /// record. An empty or half-restored store would otherwise call the whole
    /// library an orphan.
    case noReferencedFileFound
}

/// What one media sweep did: files removed, bytes reclaimed, records cleared
/// because the file they named was already gone, the guard that stopped the
/// sweep early if any, and removals that were attempted but failed.
public struct MediaSweepReport: Equatable, Sendable {
    public let files: Int
    public let bytes: Int64
    public let clearedRecords: Int
    public let skipped: MediaSweepSkip?
    public let failedRemovals: Int

    public init(
        files: Int,
        bytes: Int64,
        clearedRecords: Int,
        skipped: MediaSweepSkip? = nil,
        failedRemovals: Int = 0
    ) {
        self.files = files
        self.bytes = bytes
        self.clearedRecords = clearedRecords
        self.skipped = skipped
        self.failedRemovals = failedRemovals
    }
}

extension LocalLibraryStore {
    /// The coordinator's status writes: a row for an episode the library no longer has is not created.
    public func save(downloadStatus download: PodcastDownload) throws {
        try save(download: download, requireEpisode: true)
    }

    /// `requireEpisode` also refuses to create a row for an episode the library does not know (removed
    /// outright, such as by unsubscribing); without it only an episode that is known and keeps no media
    /// is refused.
    public func save(download: PodcastDownload, requireEpisode: Bool = false) throws {
        try requirePodcastEpisodeLocalAdmission(episodeID: download.episodeID)
        let context = ModelContext(container)
        let episodeID = download.episodeID.rawValue
        var descriptor = FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>(
            predicate: #Predicate { $0.episodeID == episodeID }
        )
        descriptor.fetchLimit = 1
        if let existing = try context.fetch(descriptor).first {
            existing.status = download.status.rawValue; existing.bytesReceived = download.bytesReceived; existing.expectedByteCount = download.expectedByteCount
            existing.localURL = download.localURL?.absoluteString; existing.contentHash = download.contentHash; existing.updatedAt = download.updatedAt.date
            existing.failureKind = download.failureKind?.rawValue
        } else {
            // A row is created only for an episode that still keeps media, so a late status write
            // cannot bring one back after cleanup or an unsubscribe.
            guard try episodeAcceptsDownload(download.episodeID, in: context, allowingUnknown: !requireEpisode) else { return }
            context.insert(LocalLibrarySchemaV10Models.PodcastDownloadRecord(download))
        }
        try context.save()
    }

    public func save(downloadState download: PodcastDownload) throws { try save(download: download) }

    /// Atomically commits immutable downloaded media metadata and its completed state.
    ///
    /// A forced re-download that lands different bytes repoints the episode at
    /// a new file. The revision records that named the previous file describe
    /// audio that no longer exists, so they go the way `replaceReadyRevision`
    /// removes a superseded revision: record, transcript, and playback binding
    /// together, in the same save. The previous file itself is deleted only
    /// after that save succeeds, and only if no surviving record still names
    /// it -- a file another episode shares is kept, and a re-download of
    /// identical content deletes nothing.
    public func finalizePodcastDownload(
        revision: AudioRevision, mediaURL: URL, download: PodcastDownload, requireEpisode: Bool = false
    ) throws {
        try requirePodcastEpisodeLocalAdmission(episodeID: revision.itemID)
        guard revision.itemID == download.episodeID,
              download.status == .completed,
              download.localURL == mediaURL,
              download.contentHash == revision.contentHash,
              download.bytesReceived == revision.byteCount else {
            throw LocalLibraryStoreError.invalidPodcastState("completed download revision")
        }
        let context = ModelContext(container)
        // Nothing is recorded for an episode that no longer keeps media (see `episodeAcceptsDownload`),
        // even inside a soft Skip's Undo window: a download that finishes then must not replace the
        // audio the player may have loaded.
        guard try episodeAcceptsDownload(revision.itemID, in: context, allowingUnknown: !requireEpisode) else {
            throw LocalLibraryStoreError.invalidPodcastState("download finished for an episode that keeps no media")
        }
        let revisions = try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
        if let existing = revisions.first(where: { $0.id == revision.revisionID.rawValue }) {
            guard existing.itemID == revision.itemID.rawValue,
                  existing.contentHash == revision.contentHash,
                  existing.mediaURL == mediaURL.absoluteString else {
                throw LocalLibraryStoreError.immutableRevision(revision.revisionID, site: .finalizedDownload)
            }
        } else {
            context.insert(LocalLibrarySchemaV3Models.RevisionRecord(revision, mediaURL: mediaURL))
        }
        let downloads = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
        var previousMediaURL: URL?
        if let existing = downloads.first(where: { $0.episodeID == download.episodeID.rawValue }) {
            previousMediaURL = existing.localURL.flatMap(URL.init)
            existing.status = download.status.rawValue
            existing.bytesReceived = download.bytesReceived
            existing.expectedByteCount = download.expectedByteCount
            existing.localURL = download.localURL?.absoluteString
            existing.contentHash = download.contentHash
            existing.updatedAt = download.updatedAt.date
            existing.failureKind = download.failureKind?.rawValue
        } else {
            context.insert(LocalLibrarySchemaV10Models.PodcastDownloadRecord(download))
        }
        if let previousMediaURL,
           previousMediaURL.standardizedFileURL.path != mediaURL.standardizedFileURL.path {
            let superseded = revisions.filter {
                $0.itemID == revision.itemID.rawValue
                    && $0.id != revision.revisionID.rawValue
                    && $0.mediaURL.flatMap(URL.init)?.standardizedFileURL.path == previousMediaURL.standardizedFileURL.path
            }
            try deleteRevisionScopedRecords(
                itemID: revision.itemID.rawValue,
                revisionIDs: Set(superseded.map(\.id)),
                includingOutcomes: false,
                in: context
            )
        }
        try context.save()
        if let previousMediaURL {
            deleteMediaIfUnreferenced([previousMediaURL])
        }
    }

    /// Replaces one episode's audio revision with a prepared successor.
    ///
    /// Preparation rewrites the audio, so the superseded revision is not
    /// history: its bytes stop existing. Leaving its record behind would leave
    /// the store describing a file nothing can open, and `readyRevision` would
    /// hand it out the moment a newer record was missing. Revision records are
    /// immutable, so the old one is removed rather than edited, along with the
    /// transcript that described audio that is gone.
    ///
    /// What a replacement expects the superseded revision's saved place to be.
    /// The place it carries was computed from a read before the save; another
    /// device can save a newer place in between, and the save deletes the
    /// superseded place, so a caller that carries a place says which one.
    public enum SupersededPlaybackExpectation: Equatable, Sendable {
        case unchecked
        /// The place (or its absence, nil) the carried place was computed from.
        case unchanged(PlaybackState?)
    }

    /// The superseded revision's place changed after the carry was computed.
    public struct SupersededPlaybackMoved: Error, Equatable {}

    /// Everything lands in one save. A partial commit here is the case that
    /// loses an episode: the caller deletes the original file once this
    /// returns, and it must never delete a file the store still points at.
    public func replaceReadyRevision(
        _ revision: AudioRevision,
        mediaURL: URL,
        transcript: Transcript,
        download: PodcastDownload,
        superseding superseded: RevisionID,
        outcome: PodcastPreparationOutcome,
        carrying playback: PlaybackState? = nil,
        expectingSupersededPlayback expected: SupersededPlaybackExpectation = .unchecked,
        lifetimeStatistics: [LifetimeStatisticContribution] = []
    ) throws {
        try requirePodcastEpisodeLocalAdmission(episodeID: revision.itemID)
        try validatePreparedRecords(
            revision: revision, mediaURL: mediaURL, transcript: transcript,
            download: download, outcome: outcome)
        guard playback == nil || (playback?.itemID == revision.itemID && playback?.revisionID == revision.revisionID) else {
            throw LocalLibraryStoreError.revisionBelongsToDifferentItem
        }
        guard superseded != revision.revisionID else {
            throw LocalLibraryStoreError.immutableRevision(revision.revisionID, site: .replacementSupersedesItself)
        }
        // Checked inside the save's actor turn: no other write can land between
        // this read and the delete of the superseded place below.
        if case .unchanged(let snapshot) = expected,
           try playbackState(for: revision.itemID, revisionID: superseded) != snapshot {
            throw SupersededPlaybackMoved()
        }
        let context = ModelContext(container)
        try upsertRevisionRecord(revision, mediaURL: mediaURL, site: .replacement, in: context)
        try upsert(transcript, in: context)

        try deleteRevisionScopedRecords(
            itemID: revision.itemID.rawValue,
            revisionIDs: [superseded.rawValue],
            includingOutcomes: false,
            preservingTranscriptHistory: true,
            in: context
        )
        if let playback {
            context.insert(LocalLibrarySchemaV21Models.PlaybackRecord(playback))
        }

        try upsertDownloadRecord(download, in: context)
        try upsertPreparationOutcome(outcome, in: context)
        try appendLifetimeStatistics(lifetimeStatistics, in: context)
        try checkBackgroundPreparation(for: revision.itemID)
        try context.save()
    }

    /// Validates identity and byte consistency across a prepared revision, its
    /// transcript, completed download and outcome before staging any write.
    func validatePreparedRecords(
        revision: AudioRevision,
        mediaURL: URL,
        transcript: Transcript,
        download: PodcastDownload,
        outcome: PodcastPreparationOutcome
    ) throws {
        guard transcript.itemID == revision.itemID, transcript.revisionID == revision.revisionID else {
            throw LocalLibraryStoreError.revisionBelongsToDifferentItem
        }
        guard outcome.episodeID == revision.itemID, outcome.revisionID == revision.revisionID else {
            throw LocalLibraryStoreError.revisionBelongsToDifferentItem
        }
        guard revision.itemID == download.episodeID, download.status == .completed,
              download.localURL == mediaURL, download.contentHash == revision.contentHash,
              download.bytesReceived == revision.byteCount else {
            throw LocalLibraryStoreError.invalidPodcastState("prepared download revision")
        }
    }

    /// Stages one immutable revision record, refusing to overwrite mismatched bytes.
    func upsertRevisionRecord(
        _ revision: AudioRevision,
        mediaURL: URL,
        site: ImmutableRevisionSite,
        in context: ModelContext
    ) throws {
        let revisions = try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
        if let existing = revisions.first(where: { $0.id == revision.revisionID.rawValue }) {
            guard existing.itemID == revision.itemID.rawValue,
                  existing.contentHash == revision.contentHash,
                  existing.mediaURL == mediaURL.absoluteString else {
                throw LocalLibraryStoreError.immutableRevision(revision.revisionID, site: site)
            }
        } else {
            context.insert(LocalLibrarySchemaV3Models.RevisionRecord(revision, mediaURL: mediaURL))
        }
    }

    /// Stages one podcast download row without committing the context.
    func upsertDownloadRecord(_ download: PodcastDownload, in context: ModelContext) throws {
        let downloads = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
        if let existing = downloads.first(where: { $0.episodeID == download.episodeID.rawValue }) {
            existing.status = download.status.rawValue
            existing.bytesReceived = download.bytesReceived
            existing.expectedByteCount = download.expectedByteCount
            existing.localURL = download.localURL?.absoluteString
            existing.contentHash = download.contentHash
            existing.updatedAt = download.updatedAt.date
            existing.failureKind = download.failureKind?.rawValue
        } else {
            context.insert(LocalLibrarySchemaV10Models.PodcastDownloadRecord(download))
        }
    }

    /// Stages deletion of revision audio and playback rows scoped to `revisionIDs`.
    /// `preservingTranscriptHistory` keeps only the exact revision's cues after a
    /// replacement, so a later offline Notebook capture cannot inherit newer words.
    /// Preparation outcomes remain on superseding paths and are removed only when
    /// the audio itself is reclaimed. Item-scoped rows are untouched, and the
    /// caller performs the single `context.save()`.
    func deleteRevisionScopedRecords(
        itemID: String, revisionIDs: Set<String>, includingOutcomes: Bool,
        preservingTranscriptHistory: Bool = false, in context: ModelContext
    ) throws {
        guard !revisionIDs.isEmpty else { return }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
        where record.itemID == itemID && revisionIDs.contains(record.id) {
            context.delete(record)
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV7Models.TranscriptRecord>())
        where record.itemID == itemID && revisionIDs.contains(record.revisionID) {
            if preservingTranscriptHistory, let cues = record.cues {
                context.insert(LocalLibrarySchemaV23Models.NotebookRevisionCuesRecord(id: record.id, cues: cues))
            }
            context.delete(record)
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV21Models.PlaybackRecord>())
        where record.itemID == itemID && revisionIDs.contains(record.revisionID) {
            context.delete(record)
        }
        guard includingOutcomes else { return }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastPreparationOutcomeRecord>())
        where record.episodeID == itemID && revisionIDs.contains(record.revisionID) {
            context.delete(record)
        }
    }

    /// Every media path the store's records name -- revisions, downloads, and
    /// artwork -- and how many of them are file URLs outside the library
    /// directory. A stored path outside means the store and this disk describe
    /// different locations, which is the disagreement a sweep must not settle
    /// by deleting.
    func storedMediaPaths() throws -> (reachable: Set<String>, outsideLibrary: Int) {
        let context = ModelContext(container)
        var reachable: Set<String> = []
        var outsideLibrary = 0
        func collect(_ value: String?) {
            guard let value, let url = URL(string: value) else { return }
            reachable.formUnion(MediaPathIdentity.keys(for: url))
            if url.isFileURL, !isInsideLibraryDirectory(url) { outsideLibrary += 1 }
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>()) {
            collect(record.mediaURL)
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>()) {
            collect(record.localURL)
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastArtworkRecord>()) {
            collect(record.localURL)
        }
        return (reachable, outsideLibrary)
    }

    /// The paths any reachable record still names: revisions, downloads, and
    /// artwork. A file not in this set and not in flight is an orphan.
    private func reachableMediaPaths() throws -> Set<String> {
        try storedMediaPaths().reachable
    }

    /// One walk of `directories`: every regular file it saw, and the subset no
    /// reachable record names, no in-flight writer holds, and the caller did
    /// not exclude. The sweep needs the full found set to tell "some orphans
    /// in a healthy library" from "an empty store facing a full disk".
    private func walkMedia(
        in directories: [URL],
        excluding: Set<URL>,
        reachable: Set<String>
    ) -> (found: [URL], unreferenced: [URL]) {
        let inFlight = inFlightMedia.inFlightPaths
        let excluded = Set(excluding.flatMap(MediaPathIdentity.keys(for:)))
        let manager = FileManager.default
        var found: [URL] = []
        var unreferenced: [URL] = []
        for directory in directories {
            guard let walker = manager.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [],
                errorHandler: { _, _ in true }
            ) else { continue }
            for case let url as URL in walker {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    continue
                }
                found.append(url)
                let keys = MediaPathIdentity.keys(for: url)
                guard reachable.isDisjoint(with: keys), inFlight.isDisjoint(with: keys), excluded.isDisjoint(with: keys) else { continue }
                unreferenced.append(url)
            }
        }
        return (found, unreferenced.sorted { $0.path < $1.path })
    }

    /// The media files under `directories` that no reachable record names, no
    /// in-flight writer holds, and the caller did not exclude. Read-only: the
    /// audit deletes nothing, and the sweep reaches the same answer from one
    /// walk of the same directories.
    public func unreferencedMediaFiles(in directories: [URL], excluding: Set<URL> = []) throws -> [URL] {
        let reachable = try storedMediaPaths().reachable
        return walkMedia(in: directories, excluding: excluding, reachable: reachable).unreferenced
    }

    /// Deletes each listed file the current store no longer names.
    ///
    /// This is the single deletion primitive for removal paths: dismissal,
    /// unsubscribe, and the sweep all funnel through it, so they agree on what
    /// "unreferenced" means. A path outside the library directory is never
    /// removed, a surviving record naming the path keeps it, and the in-flight
    /// registry is consulted immediately before each removal. A file that is
    /// missing is skipped, and a removal that fails is skipped and counted in
    /// the report's `failedRemovals` rather than failing the caller.
    @discardableResult
    public func deleteMediaIfUnreferenced(_ urls: [URL]) -> MediaSweepReport {
        guard let reachable = try? reachableMediaPaths() else {
            return MediaSweepReport(files: 0, bytes: 0, clearedRecords: 0)
        }
        let manager = FileManager.default
        var files = 0
        var bytes: Int64 = 0
        var failedRemovals = 0
        for url in urls {
            let keys = MediaPathIdentity.keys(for: url)
            guard isInsideLibraryDirectory(url), reachable.isDisjoint(with: keys), !inFlightMedia.isInFlight(url) else {
                continue
            }
            guard let size = Self.regularFileSize(at: url) else { continue }
            do {
                try manager.removeItem(at: url)
                files += 1
                bytes += size
            } catch {
                failedRemovals += 1
            }
        }
        return MediaSweepReport(files: files, bytes: bytes, clearedRecords: 0, failedRemovals: failedRemovals)
    }

    /// Deletes the unreferenced media under `directories` and reconciles the
    /// records whose files are already gone.
    ///
    /// Deletion is direct: episode audio is a public download that can be
    /// fetched again, so the sweep keeps no quarantine, manifest, or restore.
    /// The audit runs first, in this method, and the in-flight registry is
    /// consulted again immediately before each removal so a writer that
    /// registered in between keeps its file. Only the directories the caller
    /// names are walked, and only files inside the library directory are
    /// removed. A removal that fails is skipped and counted in the report's
    /// `failedRemovals` instead of stopping the sweep.
    ///
    /// Two guards win over any deletion or clearing, because an empty or
    /// relocated store would otherwise describe the whole library as orphaned.
    /// When a record names a stored media path outside the library directory,
    /// nothing is touched and the report carries
    /// `.storedPathOutsideLibrary(count:)`. When the walk finds regular files
    /// but not one of them is in the reachable set, nothing is touched and the
    /// report carries `.noReferencedFileFound`. With some found files
    /// referenced, ordinary orphan cleanup runs as before.
    ///
    /// The other direction is reconciled too: a completed download record or a
    /// revision record whose file is missing is cleared, because a record
    /// naming audio that does not exist is the same lie as an unowned file. A
    /// missing library media directory disables clearing entirely, so an
    /// unmounted volume is not mistaken for an emptied library.
    public func sweepUnreferencedMedia(
        in directories: [URL],
        excluding: Set<URL> = []
    ) async throws -> MediaSweepReport {
        let stored = try storedMediaPaths()
        guard stored.outsideLibrary == 0 else {
            return MediaSweepReport(
                files: 0, bytes: 0, clearedRecords: 0,
                skipped: .storedPathOutsideLibrary(count: stored.outsideLibrary)
            )
        }
        let walk = walkMedia(in: directories, excluding: excluding, reachable: stored.reachable)
        let foundReferencedFile = walk.found.contains(where: {
            !stored.reachable.isDisjoint(with: MediaPathIdentity.keys(for: $0))
        })
        guard walk.found.isEmpty || foundReferencedFile else {
            return MediaSweepReport(files: 0, bytes: 0, clearedRecords: 0, skipped: .noReferencedFileFound)
        }
        let manager = FileManager.default
        var files = 0
        var bytes: Int64 = 0
        var failedRemovals = 0
        for url in walk.unreferenced {
            guard isInsideLibraryDirectory(url), !inFlightMedia.isInFlight(url) else { continue }
            guard let size = Self.regularFileSize(at: url) else { continue }
            do {
                try manager.removeItem(at: url)
                files += 1
                bytes += size
            } catch {
                failedRemovals += 1
            }
        }
        return MediaSweepReport(
            files: files, bytes: bytes, clearedRecords: try clearRecordsForMissingMedia(),
            failedRemovals: failedRemovals
        )
    }

    /// Whether `url` resolves inside this store's library directory.
    ///
    /// Both the library directory and `url` are symlink-resolved and
    /// standardized before comparison so a symlinked directory or file pointing
    /// outside the library is refused (and any resolution failure fails closed).
    func isInsideLibraryDirectory(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let libraryDirectory = self.url.deletingLastPathComponent()
        guard let resolvedLibrary = MediaPathIdentity.resolvedPath(for: libraryDirectory),
              let resolvedCandidate = MediaPathIdentity.resolvedPath(for: url) else {
            return false
        }
        let prefix = resolvedLibrary.hasSuffix("/") ? resolvedLibrary : resolvedLibrary + "/"
        return resolvedCandidate.hasPrefix(prefix) && resolvedCandidate.count > prefix.count
    }

    /// The size of `url` when it is a regular file, or nil when it is missing,
    /// a directory, or otherwise not removable media.
    private static func regularFileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return nil }
        return Int64(values.fileSize ?? 0)
    }

    /// Clears the records whose named media file is gone.
    ///
    /// A completed download loses its record entirely, which is how
    /// `download(for:)` reports "never downloaded"; a missing revision loses its
    /// record together with the transcript and playback rows for that revision,
    /// and its preparation outcome as well. Revision IDs are derived from
    /// content, so a later re-download of the same bytes reuses the ID, and a
    /// stale `.current` outcome left behind would claim the new download was
    /// already prepared. A revision that names no media is not an audio record
    /// and is left alone. A path an in-flight registration holds is left alone,
    /// and nothing is cleared while the library media directory itself is
    /// missing.
    private func clearRecordsForMissingMedia() throws -> Int {
        let manager = FileManager.default
        let mediaDirectory = self.url.deletingLastPathComponent().appendingPathComponent("media", isDirectory: true)
        guard manager.fileExists(atPath: mediaDirectory.path) else { return 0 }
        let context = ModelContext(container)
        var cleared = 0
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
        where record.status == PodcastDownloadStatus.completed.rawValue {
            if let mediaURL = record.localURL.flatMap(URL.init),
               manager.fileExists(atPath: mediaURL.path) || inFlightMedia.isInFlight(mediaURL) {
                continue
            }
            context.delete(record)
            cleared += 1
        }
        var missingRevisionsByItem: [String: Set<String>] = [:]
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>()) {
            guard let mediaURL = record.mediaURL.flatMap(URL.init) else { continue }
            if manager.fileExists(atPath: mediaURL.path) || inFlightMedia.isInFlight(mediaURL) { continue }
            missingRevisionsByItem[record.itemID, default: []].insert(record.id)
            cleared += 1
        }
        for (itemID, revisionIDs) in missingRevisionsByItem.sorted(by: { $0.key < $1.key }) {
            try deleteRevisionScopedRecords(
                itemID: itemID, revisionIDs: revisionIDs, includingOutcomes: true, in: context
            )
        }
        if cleared > 0 { try context.save() }
        return cleared
    }

    public func download(for episodeID: ItemID) throws -> PodcastDownload? {
        let context = ModelContext(container)
        guard let record = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>()).first(where: { $0.episodeID == episodeID.rawValue }),
              let episodeID = try? ItemID(rawValue: record.episodeID), let status = PodcastDownloadStatus(rawValue: record.status) else { return nil }
        return try PodcastDownload(episodeID: episodeID, status: status, bytesReceived: record.bytesReceived,
                                   expectedByteCount: record.expectedByteCount, localURL: record.localURL.flatMap(URL.init),
                                   contentHash: record.contentHash, updatedAt: Timestamp(record.updatedAt),
                                   failureKind: record.failureKind.flatMap(PodcastDownloadFailureKind.init(rawValue:)))
    }

    public func downloads() throws -> [PodcastDownload] {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>()).compactMap { record in
            guard let episodeID = try? ItemID(rawValue: record.episodeID), let status = PodcastDownloadStatus(rawValue: record.status) else { return nil }
            return try? PodcastDownload(episodeID: episodeID, status: status, bytesReceived: record.bytesReceived,
                                        expectedByteCount: record.expectedByteCount, localURL: record.localURL.flatMap(URL.init),
                                        contentHash: record.contentHash, updatedAt: Timestamp(record.updatedAt),
                                        failureKind: record.failureKind.flatMap(PodcastDownloadFailureKind.init(rawValue:)))
        }
    }

    // MARK: Preparation outcome, listening completion, and retirement (V10)

}
