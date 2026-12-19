import Foundation
import os

/// One local record for an Off-peak opening. The opening date is its identity,
/// matching `WiltedOffPeakBatch`.
struct WiltedWindowRecord: Codable, Equatable, Sendable {
    enum TranscriptionMode: String, Codable, Equatable, Sendable {
        case local
        case cloud
    }
    enum Outcome: String, Codable, Equatable, Sendable {
        case prepared, failed, skipped, abandoned
    }
    struct Episode: Codable, Equatable, Sendable {
        let itemID: String
        let title: String
        let startedAt: Date?
        let finishedAt: Date?
        let outcome: Outcome
        let failureReason: String?
        let transcriptionSeconds: Double?
        let cloudExecutionSeconds: Double?
        let estimatedUSD: Double?

        init(
            itemID: String, title: String, startedAt: Date? = nil, finishedAt: Date? = nil,
            outcome: Outcome, failureReason: String? = nil, transcriptionSeconds: Double? = nil,
            cloudExecutionSeconds: Double? = nil, estimatedUSD: Double? = nil
        ) {
            self.itemID = itemID
            self.title = title
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.outcome = outcome
            self.failureReason = failureReason
            self.transcriptionSeconds = transcriptionSeconds
            self.cloudExecutionSeconds = cloudExecutionSeconds
            self.estimatedUSD = estimatedUSD
        }
    }
    var opening: Date
    var closedAt: Date?
    var transcriptionMode: TranscriptionMode
    var readinessSummary: String?
    var episodes: [Episode]

    init(
        opening: Date, closedAt: Date? = nil, transcriptionMode: TranscriptionMode = .local,
        readinessSummary: String? = nil, episodes: [Episode] = []
    ) {
        self.opening = opening
        self.closedAt = closedAt
        self.transcriptionMode = transcriptionMode
        self.readinessSummary = readinessSummary
        self.episodes = episodes
    }
}

/// An atomic, owner-only JSON store of recent Off-peak window records. Both
/// the foreground app and the after-Quit helper write it under the batch
/// file's cross-process lock.
struct WiltedWindowLedger: Sendable {
    typealias LedgerError = WiltedLockedFileError
    typealias Record = WiltedWindowRecord
    typealias Episode = WiltedWindowRecord.Episode
    typealias EpisodeOutcome = WiltedWindowRecord.Outcome
    typealias TranscriptionMode = WiltedWindowRecord.TranscriptionMode

    static let fileName = "off-peak-windows.json"
    static let lockName = "off-peak-batch.lock"
    static let maximumBytes = 256 * 1024
    static let maximumRecords = 64
    static let retentionInterval: TimeInterval = 14 * 24 * 60 * 60
    static let maximumItemIDCharacters = 256
    static let maximumTitleCharacters = 200
    static let maximumFailureReasonCharacters = 120
    static let maximumReadinessSummaryCharacters = 512
    static let logger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Window")

    let directory: URL
    private let file: WiltedLockedFile

    init(directory: URL) {
        self.directory = directory
        file = WiltedLockedFile(
            directory: directory, fileName: Self.fileName,
            lockName: Self.lockName, maximumBytes: Self.maximumBytes
        )
    }

    /// Runs a ledger operation off the main thread with the batch ledger's
    /// lock retry semantics.
    func perform<Value: Sendable>(_ operation: @escaping @Sendable (WiltedWindowLedger) throws -> Value) async throws -> Value {
        try await file.perform { _ in try operation(self) }
    }

    /// Creates or resumes the record for one opening.
    @discardableResult
    func open(
        opening: Date,
        now: Date = Date(),
        transcriptionMode: TranscriptionMode = .local,
        readinessSummary: String? = nil
    ) throws -> Record {
        guard Self.isFinite(opening), Self.isFinite(now) else {
            throw LedgerError.invalidRecord
        }
        let summary = readinessSummary.flatMap(Self.sanitizedSummary)
        let result = try file.withLock { () -> (Record, Bool) in
            var records = try readRecordsForUpdate()
            if let index = records.firstIndex(where: { Self.sameOpening($0.opening, opening) }) {
                records[index].transcriptionMode = transcriptionMode
                if let summary { records[index].readinessSummary = summary }
                let record = records[index]
                try persist(&records, now: now)
                return (record, false)
            }
            let record = Record(
                opening: opening, closedAt: nil, transcriptionMode: transcriptionMode,
                readinessSummary: summary, episodes: []
            )
            records.append(record)
            try persist(&records, now: now)
            return (record, true)
        }
        if result.1 {
            Self.logger.notice(
                "window opened opening=\(opening.timeIntervalSince1970, privacy: .public) mode=\(transcriptionMode.rawValue, privacy: .public)"
            )
        } else {
            Self.logger.notice(
                "window resumed opening=\(opening.timeIntervalSince1970, privacy: .public) mode=\(transcriptionMode.rawValue, privacy: .public)"
            )
        }
        return result.0
    }

    /// Adds or updates one episode's terminal outcome, optionally closing the
    /// window in the same atomic write once every expected item is present.
    @discardableResult
    func recordEpisode(
        opening: Date,
        episode: Episode,
        now: Date = Date(),
        closeWhenAllPresent: [String]? = nil,
        closeAt: Date? = nil
    ) throws -> Record {
        let sanitized = try Self.sanitized(episode)
        guard Self.isFinite(opening), Self.isFinite(now),
              closeAt.map(Self.isFinite) ?? true else {
            throw LedgerError.invalidRecord
        }
        let result = try file.withLock { () -> (Record, Bool) in
            var records = try readRecordsForUpdate()
            let index: Int
            if let existing = records.firstIndex(where: { Self.sameOpening($0.opening, opening) }) {
                index = existing
            } else {
                records.append(Record(opening: opening, episodes: []))
                index = records.count - 1
            }
            if let episodeIndex = records[index].episodes.firstIndex(where: {
                $0.itemID == sanitized.itemID
            }) {
                records[index].episodes[episodeIndex] = sanitized
            } else {
                records[index].episodes.append(sanitized)
            }
            var closedNow = false
            if records[index].closedAt == nil, let expected = closeWhenAllPresent {
                let present = Set(records[index].episodes.map(\.itemID))
                if expected.allSatisfy(present.contains) {
                    records[index].closedAt = closeAt ?? now
                    closedNow = true
                }
            }
            let record = records[index]
            try persist(&records, now: now)
            return (record, closedNow)
        }
        Self.logger.notice(
            "window episode item=\(sanitized.itemID, privacy: .public) outcome=\(sanitized.outcome.rawValue, privacy: .public) opening=\(opening.timeIntervalSince1970, privacy: .public)"
        )
        if result.1, let closedAt = result.0.closedAt {
            logClosed(opening: opening, at: closedAt, episodes: result.0.episodes.count)
        }
        return result.0
    }

    /// Records the window's close time.
    @discardableResult
    func close(opening: Date, at date: Date = Date()) throws -> Record {
        guard Self.isFinite(opening), Self.isFinite(date) else {
            throw LedgerError.invalidRecord
        }
        let record = try file.withLock { () -> Record in
            var records = try readRecordsForUpdate()
            let index: Int
            if let existing = records.firstIndex(where: { Self.sameOpening($0.opening, opening) }) {
                index = existing
            } else {
                records.append(Record(opening: opening, episodes: []))
                index = records.count - 1
            }
            records[index].closedAt = date
            let record = records[index]
            try persist(&records, now: date)
            return record
        }
        logClosed(opening: opening, at: date, episodes: record.episodes.count)
        return record
    }

    /// Closes only when the record exists, is still open, and every expected
    /// item has a terminal episode.
    @discardableResult
    func closeIfComplete(
        opening: Date,
        expectedItemIDs: [String],
        at date: Date = Date()
    ) throws -> Record? {
        guard Self.isFinite(opening), Self.isFinite(date) else {
            throw LedgerError.invalidRecord
        }
        let result = try file.withLock { () -> (Record?, Bool) in
            var records = try readRecordsForUpdate()
            guard let index = records.firstIndex(where: { Self.sameOpening($0.opening, opening) }),
                  records[index].closedAt == nil else { return (nil, false) }
            let present = Set(records[index].episodes.map(\.itemID))
            guard expectedItemIDs.allSatisfy(present.contains) else { return (nil, false) }
            records[index].closedAt = date
            let record = records[index]
            try persist(&records, now: date)
            return (record, true)
        }
        if result.1, let record = result.0 {
            logClosed(opening: opening, at: date, episodes: record.episodes.count)
        }
        return result.0
    }

    /// Returns the newest records first. A missing file is an empty history.
    func load() throws -> [Record] {
        guard try file.existsSafely() else { return [] }
        return try file.withLock {
            guard let data = try file.read() else { return [] }
            return try Self.decode(data).sorted { $0.opening > $1.opening }
        }
    }

    /// Returns the record for one opening, if present.
    func current(opening: Date) throws -> Record? {
        guard try file.existsSafely() else { return nil }
        return try file.withLock {
            let records: [Record]
            do {
                guard let data = try file.read() else { return nil }
                records = try Self.decode(data)
            } catch LedgerError.invalidRecord, LedgerError.oversized {
                return nil
            }
            return records.first { Self.sameOpening($0.opening, opening) }
        }
    }

    private func readRecordsForUpdate() throws -> [Record] {
        do {
            guard let data = try file.read() else { return [] }
            return try Self.decode(data)
        } catch LedgerError.invalidRecord, LedgerError.oversized {
            // A damaged record is replaced by the next atomic write.
            Self.logger.notice("window record replaced after unreadable file")
            return []
        }
    }

    private func persist(_ records: inout [Record], now: Date) throws {
        let normalized = Self.normalized(records, now: now)
        let data = try Self.encoded(normalized)
        try file.write(data)
        records = normalized
    }

    func logClosed(opening: Date, at date: Date, episodes: Int) {
        Self.logger.notice("window closed opening=\(opening.timeIntervalSince1970, privacy: .public) closed=\(date.timeIntervalSince1970, privacy: .public) episodes=\(episodes, privacy: .public)")
    }

    private static func normalized(_ records: [Record], now: Date) -> [Record] {
        let cutoff = now.addingTimeInterval(-retentionInterval)
        var kept = records.filter { $0.opening >= cutoff }
        kept.sort { $0.opening > $1.opening }
        if kept.count > maximumRecords { kept = Array(kept.prefix(maximumRecords)) }
        return kept
    }

    private static func encoded(_ input: [Record]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var records = input
        var data: Data
        do { data = try encoder.encode(records) }
        catch { throw LedgerError.invalidRecord }
        while data.count > maximumBytes, records.count > 1 {
            records.removeLast()
            do { data = try encoder.encode(records) }
            catch { throw LedgerError.invalidRecord }
        }
        while data.count > maximumBytes, let oldest = records.last, !oldest.episodes.isEmpty {
            records[records.count - 1].episodes.removeFirst()
            do { data = try encoder.encode(records) }
            catch { throw LedgerError.invalidRecord }
        }
        guard data.count <= maximumBytes else { throw LedgerError.oversized }
        return data
    }

    private static func decode(_ data: Data) throws -> [Record] {
        guard !data.isEmpty else { throw LedgerError.invalidRecord }
        do {
            let records = try JSONDecoder().decode([Record].self, from: data)
            guard records.allSatisfy(valid) else { throw LedgerError.invalidRecord }
            return records
        } catch let error as LedgerError {
            throw error
        } catch {
            throw LedgerError.invalidRecord
        }
    }

    private static func valid(_ record: Record) -> Bool {
        guard isFinite(record.opening),
              record.closedAt.map(isFinite) ?? true,
              (record.readinessSummary?.count ?? 0) <= maximumReadinessSummaryCharacters,
              record.episodes.count <= 4_096 else { return false }
        var seen = Set<String>()
        for episode in record.episodes {
            guard !episode.itemID.isEmpty,
                  episode.itemID.count <= maximumItemIDCharacters,
                  !episode.itemID.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                  }),
                  episode.title.count <= maximumTitleCharacters,
                  !episode.title.unicodeScalars.contains(where: {
                      CharacterSet.controlCharacters.contains($0)
                  }),
                  episode.startedAt.map(isFinite) ?? true,
                  episode.finishedAt.map(isFinite) ?? true,
                  episode.failureReason.map({ $0.count <= maximumFailureReasonCharacters }) ?? true,
                  validOptionalAmount(episode.transcriptionSeconds),
                  validOptionalAmount(episode.cloudExecutionSeconds),
                  validOptionalAmount(episode.estimatedUSD),
                  seen.insert(episode.itemID).inserted else { return false }
        }
        return true
    }

    private static func sanitized(_ episode: Episode) throws -> Episode {
        guard !episode.itemID.isEmpty,
              episode.itemID.count <= maximumItemIDCharacters,
              !episode.itemID.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0)
              }),
              episode.startedAt.map(isFinite) ?? true,
              episode.finishedAt.map(isFinite) ?? true,
              validOptionalAmount(episode.transcriptionSeconds),
              validOptionalAmount(episode.cloudExecutionSeconds),
              validOptionalAmount(episode.estimatedUSD) else {
            throw LedgerError.invalidRecord
        }
        return Episode(
            itemID: episode.itemID,
            title: sanitizedText(episode.title, maximum: maximumTitleCharacters) ?? "",
            startedAt: episode.startedAt,
            finishedAt: episode.finishedAt,
            outcome: episode.outcome,
            failureReason: episode.failureReason.flatMap {
                sanitizedText($0, maximum: maximumFailureReasonCharacters)
            },
            transcriptionSeconds: episode.transcriptionSeconds,
            cloudExecutionSeconds: episode.cloudExecutionSeconds,
            estimatedUSD: episode.estimatedUSD
        )
    }

    private static func sanitizedSummary(_ value: String) -> String? {
        sanitizedText(value, maximum: maximumReadinessSummaryCharacters)
    }

    private static func sanitizedText(_ value: String, maximum: Int) -> String? {
        var clean = String.UnicodeScalarView()
        for scalar in value.unicodeScalars where !CharacterSet.controlCharacters.contains(scalar) {
            clean.append(scalar)
        }
        let trimmed = String(clean).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maximum))
    }

    private static func validOptionalAmount(_ value: Double?) -> Bool {
        guard let value else { return true }
        return value.isFinite && value >= 0
    }

    private static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite
    }

    private static func sameOpening(_ first: Date, _ second: Date) -> Bool {
        abs(first.timeIntervalSince(second)) < 0.001
    }
}

/// Coordinates the foreground and after-Quit writers into one window record,
/// remembering the sealed member list so the last terminal outcome closes it.
@MainActor
enum WiltedOffPeakWindowWriters {
    private static var expectedMembers: [String: [String]] = [:]

    private static func key(directory: URL, opening: Date) -> String {
        "\(directory.standardizedFileURL.path)|\(opening.timeIntervalSinceReferenceDate)"
    }

    static func admit(
        directory: URL,
        opening: Date,
        now: Date,
        memberIDs: [String],
        readinessSummary: String? = nil
    ) async {
        expectedMembers[key(directory: directory, opening: opening)] = memberIDs
        let ledger = WiltedWindowLedger(directory: directory)
        do {
            _ = try await ledger.perform {
                try $0.open(
                    opening: opening, now: now, transcriptionMode: .local,
                    readinessSummary: readinessSummary
                )
            }
        } catch {
            WiltedWindowLedger.logger.error("window record open failed")
            return
        }
        await closeIfComplete(directory: directory, opening: opening, at: now)
    }

    static func recordEpisode(
        directory: URL,
        opening: Date,
        itemID: String,
        title: String,
        startedAt: Date?,
        finishedAt: Date,
        outcome: WiltedWindowRecord.Outcome,
        failureReason: String? = nil,
        transcriptionSeconds: Double? = nil,
        cloudExecutionSeconds: Double? = nil,
        estimatedUSD: Double? = nil
    ) async {
        let episode = WiltedWindowRecord.Episode(
            itemID: itemID, title: title, startedAt: startedAt, finishedAt: finishedAt,
            outcome: outcome, failureReason: failureReason,
            transcriptionSeconds: transcriptionSeconds,
            cloudExecutionSeconds: cloudExecutionSeconds, estimatedUSD: estimatedUSD
        )
        let expected = expectedMembers[key(directory: directory, opening: opening)]
        let ledger = WiltedWindowLedger(directory: directory)
        do {
            _ = try await ledger.perform {
                try $0.recordEpisode(
                    opening: opening, episode: episode, now: finishedAt,
                    closeWhenAllPresent: expected, closeAt: finishedAt
                )
            }
        } catch {
            WiltedWindowLedger.logger.error("window record episode write failed")
        }
    }

    static func closeIfComplete(directory: URL, opening: Date, at date: Date) async {
        let key = key(directory: directory, opening: opening)
        guard let expected = expectedMembers[key] else { return }
        let ledger = WiltedWindowLedger(directory: directory)
        do {
            _ = try await ledger.perform {
                try $0.closeIfComplete(opening: opening, expectedItemIDs: expected, at: date)
            }
        } catch {
            WiltedWindowLedger.logger.error("window record close failed")
        }
    }
}
