import AVFoundation
import CryptoKit
import Foundation
import SwiftData
import WiltedDomain

/// One morning report ready to be committed: its immutable revision, its media file (already in
/// the media folder) and the display fields of its record. A report is stored as a single-volume
/// `AudiobookRecord` whose source format is `LocalLibraryStore.reportSourceFormat`, so it needs
/// no schema change and shares the audiobook ready-revision, queue and removal paths.
public struct MorningReportSave: Sendable {
    public let itemID: ItemID
    public let revision: AudioRevision
    public let mediaURL: URL
    public let title: String
    public let createdAt: Date
    public let transcriptText: String?

    public init(
        itemID: ItemID, revision: AudioRevision, mediaURL: URL, title: String, createdAt: Date,
        transcriptText: String? = nil
    ) {
        self.itemID = itemID; self.revision = revision; self.mediaURL = mediaURL
        self.title = title; self.createdAt = createdAt
        self.transcriptText = transcriptText
    }
}

/// What `LocalLibraryStore.saveMorningReport` did, decided inside the store's own write.
public enum MorningReportSaveOutcome: Equatable, Sendable {
    /// The report was committed; `retired` are the earlier reports it replaced.
    case saved(retired: [ItemID])
    /// A report with this ID was already saved; nothing changed and the caller's media is unreferenced.
    case alreadyExists
}

/// What `LocalLibraryStore.saveMorningReport(_:retiringLeased:)` committed, together with the
/// candidate media files whose revision records were deleted in that save so the caller can pass
/// them to `deleteMediaIfUnreferenced` before releasing its media deletion lease.
public struct MorningReportLeasedSaveOutcome: Equatable, Sendable {
    public let outcome: MorningReportSaveOutcome
    public let retiredMediaURLs: [URL]

    public init(outcome: MorningReportSaveOutcome, retiredMediaURLs: [URL]) {
        self.outcome = outcome
        self.retiredMediaURLs = retiredMediaURLs
    }
}

extension LocalLibraryStore {
    /// The `sourceFormat` that marks an audiobook-table row as a morning report.
    public static let reportSourceFormat = "report"

    /// A report's identity: stable for the same script on the same day, new otherwise.
    public static func reportItemID(script: String, day: String) throws -> ItemID {
        let digest = SHA256.hash(data: Data("\(day)\n\(script)".utf8)).map { String(format: "%02x", $0) }.joined()
        return try ItemID.audiobook(contentDigest: digest, layout: "report-1", volume: 0)
    }

    /// Whether a report with this ID is already saved. Callers check before writing media.
    public func hasMorningReport(_ itemID: ItemID) throws -> Bool {
        let context = ModelContext(container)
        let books = try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.AudiobookRecord>())
        return books.contains { $0.id == itemID.rawValue }
    }

    /// Earlier morning reports eligible for retirement when a new report is saved: active reports
    /// with no started playback and not queue-current.
    public func morningReportRetireCandidates(excluding itemID: ItemID? = nil) throws -> Set<ItemID> {
        let context = ModelContext(container)
        let books = try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.AudiobookRecord>())
        var candidates: Set<ItemID> = []
        for book in books where book.sourceFormat == Self.reportSourceFormat && !book.isRemoved {
            if let itemID, book.id == itemID.rawValue { continue }
            guard let candidateID = try? ItemID(rawValue: book.id) else { continue }
            if try !Self.episodeHasStartedPlayback(candidateID, in: context) {
                candidates.insert(candidateID)
            }
        }
        return candidates
    }

    /// Commits a report in one save: its ready revision and record, a place at the front of the
    /// queue, and the retirement of every earlier unstarted, non-queue-current report (its record
    /// is marked removed, its revision and queue rows are deleted in the same save, and its
    /// unreferenced media is reclaimed after the save commits). A report that is already saved is
    /// left alone and retires nothing; the existence check and the commit run in this one
    /// actor-isolated call, so of two concurrent saves for the same ID exactly one returns `.saved`.
    /// Callers with a live player should use `saveMorningReport(_:retiringLeased:)` under a
    /// `MediaDeletionLease` so an active or starting load cannot lose its file.
    @discardableResult
    public func saveMorningReport(_ report: MorningReportSave) throws -> MorningReportSaveOutcome {
        let result = try commitMorningReport(report, retiringLeased: nil)
        if !result.retiredMediaURLs.isEmpty {
            deleteMediaIfUnreferenced(result.retiredMediaURLs)
        }
        return result.outcome
    }

    /// Commits a report under a caller-held media deletion lease for `leasedIDs`. Only earlier
    /// reports in `leasedIDs` that still have no started playback and are not queue-current inside
    /// this transaction are retired; their revision and queue rows are deleted in the same save,
    /// queue-current and partly played reports keep their rows, and the retired reports' candidate
    /// media files are returned for the caller to pass to `deleteMediaIfUnreferenced` before
    /// releasing its lease.
    @discardableResult
    public func saveMorningReport(
        _ report: MorningReportSave,
        retiringLeased leasedIDs: Set<ItemID>
    ) throws -> MorningReportLeasedSaveOutcome {
        try commitMorningReport(report, retiringLeased: leasedIDs)
    }

    private func commitMorningReport(
        _ report: MorningReportSave,
        retiringLeased leasedIDs: Set<ItemID>?
    ) throws -> MorningReportLeasedSaveOutcome {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }
        let books = try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.AudiobookRecord>())
        guard !books.contains(where: { $0.id == report.itemID.rawValue }) else {
            return MorningReportLeasedSaveOutcome(outcome: .alreadyExists, retiredMediaURLs: [])
        }
        let revisions = try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
        if let existing = revisions.first(where: { $0.id == report.revision.revisionID.rawValue }) {
            guard existing.itemID == report.revision.itemID.rawValue, existing.contentHash == report.revision.contentHash,
                  existing.mediaURL == report.mediaURL.absoluteString else {
                throw LocalLibraryStoreError.immutableRevision(report.revision.revisionID, site: .readyRevision)
            }
        } else {
            context.insert(LocalLibrarySchemaV3Models.RevisionRecord(report.revision, mediaURL: report.mediaURL))
        }
        // A report finishes through its playback record (played to the end or Mark completed);
        // only podcast episodes also get a listening record, so check both.
        var completed = Set(try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastListeningRecord>())
            .filter { $0.completedAt != nil }.map(\.id))
        completed.formUnion(try context.fetch(FetchDescriptor<LocalLibrarySchemaV21Models.PlaybackRecord>())
            .filter(\.completed).map(\.itemID))
        var retiredBooks: [LocalLibrarySchemaV17Models.AudiobookRecord] = []
        for book in books where book.sourceFormat == Self.reportSourceFormat && !book.isRemoved {
            guard let candidateID = try? ItemID(rawValue: book.id) else { continue }
            if let leasedIDs, !leasedIDs.contains(candidateID) { continue }
            if try !Self.episodeHasStartedPlayback(candidateID, in: context) {
                retiredBooks.append(book)
            }
        }
        for book in retiredBooks { book.isRemoved = true }
        let retired = Set(retiredBooks.map(\.id))
        let retiredMediaURLs = retired.isEmpty
            ? []
            : try Self.deleteMediaRecords(forEpisodesWithIDs: retired, in: context)

        let earlierReports = Set(books.filter { $0.sourceFormat == Self.reportSourceFormat }.map(\.id))
        let queue = try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastQueueRecord>())
        var removedQueueIDs: Set<String> = []
        for record in queue where earlierReports.contains(record.episodeID) {
            let isQueueCurrent = record.position >= Self.podcastCurrentPositionOffset
            // Retired reports leave the queue; completed non-current reports also leave the queue
            // so yesterday's finished report does not linger. Queue-current, partly played, and
            // lease-refused reports stay in the queue.
            if retired.contains(record.episodeID) || (completed.contains(record.episodeID) && !isQueueCurrent) {
                context.delete(record)
                removedQueueIDs.insert(record.episodeID)
            }
        }
        // Stored positions keep the current-item offset, so shifting every surviving row by one
        // keeps order and the current marker; the new report takes position 0.
        for record in queue where !removedQueueIDs.contains(record.episodeID) { record.position += 1 }
        context.insert(LocalLibrarySchemaV17Models.AudiobookRecord(
            id: report.itemID.rawValue, title: report.title, author: nil,
            durationSeconds: report.revision.durationSeconds, chapters: Data("[]".utf8),
            sourceFormat: Self.reportSourceFormat, volumeIndex: 0, volumeCount: 1, createdAt: report.createdAt
        ))
        context.insert(LocalLibrarySchemaV6Models.PodcastQueueRecord(
            try PodcastQueueEntry(episodeID: report.itemID, position: 0, addedAt: Timestamp(report.createdAt))
        ))
        if let text = report.transcriptText {
            let transcript: Transcript
            if text.utf8.count > Transcript.maximumTextUTF8Bytes {
                transcript = try Transcript(
                    itemID: report.itemID, revisionID: report.revision.revisionID,
                    availability: .oversized, updatedAt: report.revision.createdAt
                )
            } else {
                transcript = try Transcript(
                    itemID: report.itemID, revisionID: report.revision.revisionID,
                    availability: .available, text: text, updatedAt: report.revision.createdAt
                )
            }
            try upsert(transcript, in: context)
        }
        // The report transaction must not publish after its caller has stopped.
        try Task.checkCancellation()
        try context.save()
        return MorningReportLeasedSaveOutcome(
            outcome: .saved(retired: retired.compactMap { try? ItemID(rawValue: $0) }.sorted { $0.rawValue < $1.rawValue }),
            retiredMediaURLs: retiredMediaURLs
        )
    }
}

extension LocalLibraryStore {
    /// Takes a morning report out of the queue once it has been played to the end. Called after
    /// playback has moved past it, so it never removes the item still being played. Anything that
    /// is not a completed report is left alone. Returns whether a queue row was removed.
    @discardableResult
    public func dequeueFinishedMorningReport(_ itemID: ItemID) throws -> Bool {
        let context = ModelContext(container)
        let books = try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.AudiobookRecord>())
        guard books.contains(where: { $0.id == itemID.rawValue && $0.sourceFormat == Self.reportSourceFormat })
        else { return false }
        let completed = try context.fetch(FetchDescriptor<LocalLibrarySchemaV21Models.PlaybackRecord>())
            .contains { $0.itemID == itemID.rawValue && $0.completed }
        guard completed, try podcastQueueState().episodeIDs.contains(itemID) else { return false }
        try removePodcastQueueEpisode(itemID)
        return true
    }

    /// Takes every completed morning report out of the queue, for launch, when nothing is
    /// playing yet. Returns how many queue rows were removed.
    @discardableResult
    public func dequeueFinishedMorningReports() throws -> Int {
        let context = ModelContext(container)
        let reports = Set(try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.AudiobookRecord>())
            .filter { $0.sourceFormat == Self.reportSourceFormat }.map(\.id))
        let completed = Set(try context.fetch(FetchDescriptor<LocalLibrarySchemaV21Models.PlaybackRecord>())
            .filter(\.completed).map(\.itemID))
        let finished = try podcastQueueState().episodeIDs.filter {
            reports.contains($0.rawValue) && completed.contains($0.rawValue)
        }
        for itemID in finished { try removePodcastQueueEpisode(itemID) }
        return finished.count
    }
}

/// Encodes a synthesized report as mono AAC at the speech rate.
public enum MorningReportAudio {
    /// Writes `samples` into a temp file whose name ends in `.m4a`, reads it back, and renames it to
    /// `destination` (which must end in `.m4a`). The temp name matters: `AVAudioFile` picks the
    /// container from the extension, and a file written under another one (as `AudioAssembler`'s
    /// `.tmp-<uuid>` names are) is not loadable by `AVURLAsset` after a rename. Returns the duration
    /// of the finished file in seconds.
    public static func write(samples: [Float], sampleRate: Int, to destination: URL) throws -> Double {
        guard !samples.isEmpty, sampleRate > 0, samples.allSatisfy(\.isFinite) else {
            throw AudioAssemblerError.invalidPCM("the speech result has no usable samples")
        }
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.deletingPathExtension().lastPathComponent)-\(UUID().uuidString).tmp.m4a")
        defer { try? FileManager.default.removeItem(at: temp) }
        let rate = Double(sampleRate)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else {
            throw AudioAssemblerError.invalidPCM("could not create the PCM format")
        }
        do {
            let file = try AVAudioFile(forWriting: temp, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ])
            var offset = 0
            while offset < samples.count {
                if Task.isCancelled { throw AudioAssemblerError.cancelled }
                let count = min(1 << 14, samples.count - offset)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                      let channel = buffer.floatChannelData?[0] else {
                    throw AudioAssemblerError.invalidPCM("could not allocate a PCM chunk")
                }
                buffer.frameLength = AVAudioFrameCount(count)
                samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!.advanced(by: offset), count: count) }
                try file.write(from: buffer)
                offset += count
            }
        }
        let expected = Double(samples.count) / rate
        let written = try AVAudioFile(forReading: temp)
        let duration = Double(written.length) / written.processingFormat.sampleRate
        guard duration.isFinite, abs(duration - expected) <= max(0.2, expected * 0.02) else {
            throw AudioAssemblerError.invalidAudio("the report file is \(duration) s, expected \(expected) s")
        }
        try FileManager.default.moveItem(at: temp, to: destination)
        return duration
    }
}
