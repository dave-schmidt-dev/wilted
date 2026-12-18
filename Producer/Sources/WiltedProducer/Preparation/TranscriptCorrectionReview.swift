import Darwin
import Foundation
import OSLog
import WiltedDomain

/// Classification of every replacement entry proposed by the two correction
/// replies: either both replies agree on it, or it is held with one reason.
extension TranscriptCorrection {
    enum HeldReason: String, Equatable, Sendable {
        case overLimit
        case malformed
        case taintedSource
        case conflictingTargets
        case oneReplyOnly
    }

    enum EntryOutcome: Equatable, Sendable {
        case agreed
        case held(HeldReason)
    }

    struct Classification: Equatable, Sendable {
        let first: [EntryOutcome]
        let second: [EntryOutcome]
    }

    /// Classifies every entry of both replies using the agreement rules.
    static func classify(_ first: [Replacement], _ second: [Replacement]) -> Classification {
        guard first.count <= maximumReplacementsPerReply,
              second.count <= maximumReplacementsPerReply else {
            return Classification(
                first: Array(repeating: .held(.overLimit), count: first.count),
                second: Array(repeating: .held(.overLimit), count: second.count))
        }
        let normalizedFirst = first.map(normalizedOperandPair)
        let normalizedSecond = second.map(normalizedOperandPair)
        var targetsBySource: [String: Set<String>] = [:]
        var taintedSources: Set<String> = []
        var firstSet: Set<OperandPair> = []
        var secondSet: Set<OperandPair> = []

        func record(_ pair: Replacement, _ normalized: OperandPair?, into bucket: inout Set<OperandPair>) {
            if let normalized {
                bucket.insert(normalized)
                targetsBySource[normalized.from, default: []].insert(normalized.to)
            } else if isBoundedOperand(pair.from) {
                let trimmedFrom = pair.from.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedFrom.isEmpty { taintedSources.insert(trimmedFrom) }
            }
        }

        for (pair, normalized) in zip(first, normalizedFirst) {
            record(pair, normalized, into: &firstSet)
        }
        for (pair, normalized) in zip(second, normalizedSecond) {
            record(pair, normalized, into: &secondSet)
        }

        func classifyEntries(
            _ normalizedEntries: [OperandPair?], against other: Set<OperandPair>
        ) -> [EntryOutcome] {
            normalizedEntries.map { normalized in
                guard let normalized else { return .held(.malformed) }
                if taintedSources.contains(normalized.from) { return .held(.taintedSource) }
                if targetsBySource[normalized.from]?.count != 1 { return .held(.conflictingTargets) }
                if !other.contains(normalized) { return .held(.oneReplyOnly) }
                return .agreed
            }
        }

        return Classification(
            first: classifyEntries(normalizedFirst, against: secondSet),
            second: classifyEntries(normalizedSecond, against: firstSet))
    }
}

/// One owner-review record of all suggestions from a two-reply correction.
/// This is local-only review data, not a journal or evidence field.
struct TranscriptCorrectionReview: Codable, Equatable, Sendable {
    enum Outcome: String, Codable, Equatable, Sendable {
        case applied
        case refused
        case held
    }

    struct Suggestion: Codable, Equatable, Sendable {
        let from: String
        let to: String
        let rule: String
        let why: String
        let firstReply: Bool
        let secondReply: Bool
        let outcome: Outcome
        let reason: String?

        init(
            from: String, to: String, rule: String, why: String,
            firstReply: Bool, secondReply: Bool, outcome: Outcome, reason: String?
        ) {
            self.from = from
            self.to = to
            self.rule = rule
            self.why = why
            self.firstReply = firstReply
            self.secondReply = secondReply
            self.outcome = outcome
            self.reason = reason
        }

        private enum CodingKeys: String, CodingKey {
            case from, to, rule, why, firstReply, secondReply, outcome, reason
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            from = try container.decode(String.self, forKey: .from)
            to = try container.decode(String.self, forKey: .to)
            rule = try container.decode(String.self, forKey: .rule)
            why = try container.decode(String.self, forKey: .why)
            firstReply = try container.decode(Bool.self, forKey: .firstReply)
            secondReply = try container.decode(Bool.self, forKey: .secondReply)
            outcome = try container.decode(Outcome.self, forKey: .outcome)
            reason = try container.decodeIfPresent(String.self, forKey: .reason)
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(from, forKey: .from)
            try container.encode(to, forKey: .to)
            try container.encode(rule, forKey: .rule)
            try container.encode(why, forKey: .why)
            try container.encode(firstReply, forKey: .firstReply)
            try container.encode(secondReply, forKey: .secondReply)
            try container.encode(outcome, forKey: .outcome)
            if let reason {
                try container.encode(reason, forKey: .reason)
            } else {
                try container.encodeNil(forKey: .reason)
            }
        }
    }

    /// The parts of a review known by the correction application step; the
    /// episode identity and recording time are added when the record is made.
    struct Content: Equatable, Sendable {
        let metadata: TranscriptCorrectionAttempt.Metadata?
        let applied: Int
        let held: Int
        let refused: Int
        let suggestions: [Suggestion]
    }

    let schema: Int
    let recordedAt: String
    let episodeID: String
    let episodeTitle: String
    let provider: String?
    let modelID: String?
    let level: String?
    let correctionRevision: String?
    let applied: Int
    let held: Int
    let refused: Int
    let suggestions: [Suggestion]

    init(episode: PodcastEpisode, content: Content, recordedAt: Date = Date()) {
        self.init(
            episodeID: episode.itemID.rawValue, episodeTitle: episode.title,
            content: content, recordedAt: recordedAt)
    }

    init(episodeID: String, episodeTitle: String, content: Content, recordedAt: Date) {
        schema = 1
        self.recordedAt = Self.timestamp(recordedAt)
        self.episodeID = episodeID
        self.episodeTitle = episodeTitle
        provider = content.metadata?.provider
        modelID = content.metadata?.modelID
        level = content.metadata?.level
        correctionRevision = content.metadata == nil ? nil : Self.correctionRevisionValue
        applied = content.applied
        held = content.held
        refused = content.refused
        suggestions = content.suggestions
    }

    private enum CodingKeys: String, CodingKey {
        case schema, recordedAt, episodeID, episodeTitle, provider, modelID, level
        case correctionRevision, applied, held, refused, suggestions
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schema = try container.decode(Int.self, forKey: .schema)
        recordedAt = try container.decode(String.self, forKey: .recordedAt)
        episodeID = try container.decode(String.self, forKey: .episodeID)
        episodeTitle = try container.decode(String.self, forKey: .episodeTitle)
        provider = try container.decodeIfPresent(String.self, forKey: .provider)
        modelID = try container.decodeIfPresent(String.self, forKey: .modelID)
        level = try container.decodeIfPresent(String.self, forKey: .level)
        correctionRevision = try container.decodeIfPresent(String.self, forKey: .correctionRevision)
        applied = try container.decode(Int.self, forKey: .applied)
        held = try container.decode(Int.self, forKey: .held)
        refused = try container.decode(Int.self, forKey: .refused)
        suggestions = try container.decode([Suggestion].self, forKey: .suggestions)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(recordedAt, forKey: .recordedAt)
        try container.encode(episodeID, forKey: .episodeID)
        try container.encode(episodeTitle, forKey: .episodeTitle)
        try encodeOptional(provider, key: .provider, into: &container)
        try encodeOptional(modelID, key: .modelID, into: &container)
        try encodeOptional(level, key: .level, into: &container)
        try encodeOptional(correctionRevision, key: .correctionRevision, into: &container)
        try container.encode(applied, forKey: .applied)
        try container.encode(held, forKey: .held)
        try container.encode(refused, forKey: .refused)
        try container.encode(suggestions, forKey: .suggestions)
    }

    private func encodeOptional(
        _ value: String?, key: CodingKeys, into container: inout KeyedEncodingContainer<CodingKeys>
    ) throws {
        if let value {
            try container.encode(value, forKey: key)
        } else {
            try container.encodeNil(forKey: key)
        }
    }

    private static let correctionRevisionValue = "transcript-correction-v1"

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

private enum TranscriptCorrectionReviewKey: Hashable {
    case normalized(TranscriptCorrection.OperandPair)
    case malformed(from: String, to: String)
}

private struct TranscriptCorrectionReviewSuggestionBuilder {
    var from: String
    var to: String
    var rule: String
    var why: String
    var firstReply: Bool
    var secondReply: Bool
    var outcome: TranscriptCorrectionReview.Outcome
    var reason: String?

    var suggestion: TranscriptCorrectionReview.Suggestion {
        TranscriptCorrectionReview.Suggestion(
            from: from, to: to, rule: rule, why: why,
            firstReply: firstReply, secondReply: secondReply,
            outcome: outcome, reason: reason)
    }
}

extension TranscriptCorrectionReview {
    static let maximumReviewOperandCharacters = 128
    static let maximumReviewProseCharacters = 200

    /// Builds the distinct suggestion list and counts for one two-reply
    /// correction from the shared classification and guard verdicts.
    static func content(
        metadata: TranscriptCorrectionAttempt.Metadata?,
        first: [TranscriptCorrection.Replacement],
        second: [TranscriptCorrection.Replacement],
        text: String,
        applied: Int,
        held: Int,
        refused: Int
    ) -> Content {
        let classification = TranscriptCorrection.classify(first, second)
        var order: [TranscriptCorrectionReviewKey] = []
        var builders: [TranscriptCorrectionReviewKey: TranscriptCorrectionReviewSuggestionBuilder] = [:]

        func add(
            _ pair: TranscriptCorrection.Replacement,
            outcome: TranscriptCorrection.EntryOutcome,
            firstReply: Bool
        ) {
            let normalized = TranscriptCorrection.normalizedOperandPair(pair)
            let key: TranscriptCorrectionReviewKey
            let from: String
            let to: String
            if let normalized {
                key = .normalized(normalized)
                from = normalized.from
                to = normalized.to
            } else {
                from = reviewText(pair.from, limit: maximumReviewOperandCharacters)
                to = reviewText(pair.to, limit: maximumReviewOperandCharacters)
                key = .malformed(from: from, to: to)
            }
            if var existing = builders[key] {
                if firstReply { existing.firstReply = true } else { existing.secondReply = true }
                builders[key] = existing
                return
            }
            let suggestionOutcome: Outcome
            let reason: String?
            switch outcome {
            case .agreed:
                let refusal = TranscriptCorrection.guardReplacement(from, to, text: text)
                suggestionOutcome = refusal == nil ? .applied : .refused
                reason = refusal
            case .held(let heldReason):
                suggestionOutcome = .held
                reason = heldReason.rawValue
            }
            order.append(key)
            builders[key] = TranscriptCorrectionReviewSuggestionBuilder(
                from: from, to: to,
                rule: String(pair.rule.prefix(maximumReviewProseCharacters)),
                why: String(pair.why.prefix(maximumReviewProseCharacters)),
                firstReply: firstReply, secondReply: !firstReply,
                outcome: suggestionOutcome, reason: reason)
        }

        for (pair, outcome) in zip(first, classification.first) {
            add(pair, outcome: outcome, firstReply: true)
        }
        for (pair, outcome) in zip(second, classification.second) {
            add(pair, outcome: outcome, firstReply: false)
        }
        return Content(
            metadata: metadata, applied: applied, held: held, refused: refused,
            suggestions: order.compactMap { builders[$0]?.suggestion })
    }

    private static func reviewText(_ raw: String, limit: Int) -> String {
        String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }
}

/// Writes owner-review records beside the library, one UTC-month JSONL file
/// per month, owner-only and never synced or uploaded.
struct TranscriptCorrectionReviewLog: Sendable {
    let libraryURL: URL

    private static let logger = Logger(
        subsystem: "com.zerodelta.wilted", category: "TranscriptCorrection")
    private static let directorySuffix = ".transcript-corrections"
    private static let retainedMonthFiles = 6

    init(libraryURL: URL) {
        self.libraryURL = libraryURL
    }

    var directoryURL: URL {
        libraryURL.deletingLastPathComponent()
            .appendingPathComponent(libraryURL.lastPathComponent + Self.directorySuffix, isDirectory: true)
    }

    func append(
        _ content: TranscriptCorrectionReview.Content, episode: PodcastEpisode, at date: Date = Date()
    ) {
        let review = TranscriptCorrectionReview(episode: episode, content: content, recordedAt: date)
        append(review, monthOf: date)
    }

    func append(_ review: TranscriptCorrectionReview, monthOf date: Date) {
        do {
            try write(review, monthOf: date)
        } catch {
            Self.logger.warning("Transcript correction review record was not written")
        }
    }

    private func write(_ review: TranscriptCorrectionReview, monthOf date: Date) throws {
        let fileManager = FileManager.default
        let directory = directoryURL
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(review)
        line.append(0x0A)
        let file = directory.appendingPathComponent(Self.monthKey(date) + ".jsonl")
        let descriptor = Darwin.open(
            file.path, O_WRONLY | O_CREAT | O_APPEND, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = Darwin.close(descriptor) }
        guard Darwin.fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try line.withUnsafeBytes { buffer in
            guard let base = buffer.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw CocoaError(.fileWriteUnknown)
                }
                offset += written
            }
        }
        try prune(in: directory, fileManager: fileManager)
    }

    private func prune(in directory: URL, fileManager: FileManager) throws {
        let names = try fileManager.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".jsonl") }
            .sorted(by: >)
        guard names.count > Self.retainedMonthFiles else { return }
        for name in names.dropFirst(Self.retainedMonthFiles) {
            try fileManager.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private static func monthKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }
}
