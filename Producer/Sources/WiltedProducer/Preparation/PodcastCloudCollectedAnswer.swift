import CoreFoundation
import Foundation
import WiltedDomain

extension PodcastPreparationPipeline {
    // MARK: - Collect answer parsing

    static func peekAudioURL(in answer: Data) -> URL? {
        guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let path = object["audioPath"] as? String, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func parseCollectedAnswer(
        _ data: Data, expectedRequestID: String, expectedImageDigest: String?
    ) throws -> CollectedCloudAnswer {
        guard let envelope = try? JSONDecoder().decode(CollectedCloudEnvelope.self, from: data),
              envelope.ok, envelope.operation == "cloud-collect", envelope.protocolVersion == 2,
              envelope.requestID == expectedRequestID, envelope.audioPath.hasPrefix("/"),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawResult = root["result"] as? [String: Any],
              var worker = rawResult["worker"] as? [String: Any] else {
            throw PodcastCloudSaveError.malformed
        }
        let doc = envelope.result
        guard doc.schema == 1, doc.ok, doc.requestID == expectedRequestID,
              isHexSHA256(doc.sourceSHA256), doc.audioSeconds.isFinite, doc.audioSeconds > 0,
              let imageDigest = doc.imageDigest,
              PodcastCloudTranscriptionConfig.isValidImageDigest(imageDigest),
              let expectedImageDigest, imageDigest == expectedImageDigest,
              isHexSHA256(doc.output.sha256), doc.output.byteCount > 0,
              doc.output.changed || doc.output.sha256 == doc.sourceSHA256,
              ["checked", "failed", "off"].contains(doc.ads.outcome) else {
            throw PodcastCloudSaveError.malformed
        }
        if let workerPath = worker["audioPath"] as? String {
            guard workerPath == envelope.audioPath else { throw PodcastCloudSaveError.malformed }
        } else {
            worker["audioPath"] = envelope.audioPath
        }
        guard let workerData = try? JSONSerialization.data(withJSONObject: worker) else {
            throw PodcastCloudSaveError.malformed
        }
        let rejected = (doc.ads.rejected ?? []).compactMap { row -> RejectedBreak? in
            guard let reason = RejectedBreakReason(rawValue: row.reason) else { return nil }
            return RejectedBreak(
                startSegment: row.startSegment, endSegment: row.endSegment, kind: row.kind,
                label: row.label, advertisers: row.advertisers ?? [], reason: reason)
        }
        return CollectedCloudAnswer(
            audioURL: URL(fileURLWithPath: envelope.audioPath), sourceSHA256: doc.sourceSHA256,
            audioSeconds: doc.audioSeconds, outputSHA256: doc.output.sha256,
            outputByteCount: doc.output.byteCount, outputChanged: doc.output.changed,
            workerData: workerData, adsOutcome: doc.ads.outcome, adsFailure: doc.ads.failure,
            adsBreakCount: doc.ads.breaks?.count ?? 0, adsRejected: rejected,
            cues: doc.cues ?? [], chapters: parseCloudChapters(rawResult["chapters"]),
            spelling: parseCloudSpelling(rawResult["spelling"]))
    }

    private static func parseCloudChapters(_ raw: Any?) -> [PodcastChapterMark] {
        guard let rows = raw as? [[String: Any]],
              rows.count <= PodcastChapterDocument.maximumRawChapters else { return [] }
        var result: [PodcastChapterMark] = []
        var previousStart = -Double.infinity
        for (index, row) in rows.enumerated() {
            guard let startNumber = row["startSeconds"] as? NSNumber,
                  CFGetTypeID(startNumber) != CFBooleanGetTypeID(),
                  startNumber.doubleValue.isFinite, startNumber.doubleValue >= 0,
                  startNumber.doubleValue >= previousStart,
                  let title = row["title"] as? String,
                  title.utf8.count <= PodcastChapterDocument.maximumTitleBytes else { return [] }
            previousStart = startNumber.doubleValue
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = trimmed.isEmpty
                ? "Chapter \(index + 1)" : String(trimmed.prefix(PodcastChapterDocument.maximumTitleCharacters))
            result.append(PodcastChapterMark(title: clean, startSeconds: startNumber.doubleValue))
        }
        return result
    }

    private static func parseCloudSpelling(_ raw: Any?) -> CollectedCloudSpelling? {
        guard let object = raw as? [String: Any],
              let flag = object["requested"] as? NSNumber,
              CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
        return CollectedCloudSpelling(
            requested: flag.boolValue,
            replies: (object["replies"] as? [Any] ?? []).map { $0 as? String },
            failures: (object["failures"] as? [Any] ?? []).map { $0 as? String })
    }

    private static func isHexSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }
}

private struct CollectedCloudEnvelope: Decodable {
    struct Output: Decodable { let sha256: String; let byteCount: Int64; let changed: Bool }
    struct BreakStub: Decodable {}
    struct RejectedRow: Decodable {
        let startSegment: Int; let endSegment: Int; let kind: String; let label: String
        let advertisers: [String]?; let reason: String
    }
    struct Ads: Decodable {
        let outcome: String; let failure: String?; let breaks: [BreakStub]?; let rejected: [RejectedRow]?
    }
    struct ResultDocument: Decodable {
        let schema: Int; let ok: Bool; let requestID: String; let sourceSHA256: String
        let audioSeconds: Double; let imageDigest: String?; let output: Output
        let ads: Ads; let cues: [LabellerCue]?
    }
    let ok: Bool; let operation: String; let protocolVersion: Int
    let requestID: String; let audioPath: String; let result: ResultDocument
}

struct CollectedCloudSpelling: Sendable {
    let requested: Bool; let replies: [String?]; let failures: [String?]
}

struct CollectedCloudAnswer: Sendable {
    let audioURL: URL; let sourceSHA256: String; let audioSeconds: Double
    let outputSHA256: String; let outputByteCount: Int64; let outputChanged: Bool
    let workerData: Data; let adsOutcome: String; let adsFailure: String?
    let adsBreakCount: Int; let adsRejected: [RejectedBreak]
    let cues: [LabellerCue]; let chapters: [PodcastChapterMark]; let spelling: CollectedCloudSpelling?
}

/// Buffers journal entries during `saveCloudResult` so they commit atomically with `saveCloudPrepared`.
final class CloudJournalRecorder: @unchecked Sendable {
    private let episodeID: ItemID; private let requestID: String; private let attempt: PreparationAttemptIdentity
    private let now: @Sendable () -> Date; private let onStatus: @Sendable (PodcastPreparationProgress) -> Void
    private let lock = NSLock(); private var entries: [PreparationJournalEntry] = []; private var nextOrdinal = 0

    init(episodeID: ItemID, requestID: String, attempt: PreparationAttemptIdentity,
         now: @escaping @Sendable () -> Date, onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void) {
        self.episodeID = episodeID; self.requestID = requestID; self.attempt = attempt
        self.now = now; self.onStatus = onStatus
    }

    func emit(_ progress: PodcastPreparationProgress) {
        onStatus(progress)
        let emittedAt = Timestamp(now())
        let detail = progress.detail.isEmpty ? progress.stage : progress.detail
        guard let status = try? PreparationStatus(
            stage: progress.journalStage, detail: String(detail.prefix(1_024)),
            fraction: progress.fraction, cancellable: true, emittedAt: emittedAt,
            evidence: progress.evidence, attempt: attempt, step: progress.stage,
            executionName: progress.executionName,
            requestID: progress.executionName == nil && !progress.stage.hasPrefix("cloud.")
                ? nil : progress.requestID?.uuidString.lowercased()
        ) else { return }
        lock.withLock {
            nextOrdinal += 1
            let id = "\(requestID)|\(attempt.key)|\(progress.stage)#\(nextOrdinal)"
            entries.append(PreparationJournalEntry(id: id, itemID: episodeID, requestID: requestID, status: status))
        }
    }

    func append(_ entry: PreparationJournalEntry) { lock.withLock { entries.append(entry) } }
    func snapshot() -> [PreparationJournalEntry] { lock.withLock { entries } }
}
