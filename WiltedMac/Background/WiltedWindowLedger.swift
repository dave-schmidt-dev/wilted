import Foundation
import os

/// One local record for an Off-peak opening. The opening date is its identity,
/// matching `WiltedOffPeakBatch`.
struct WiltedWindowRecord: Codable, Equatable, Sendable {
    enum TranscriptionMode: String, Codable, Equatable, Sendable {
        case local
        case cloud
    }
    /// Where one started episode transcribed. It shares the stored mode's
    /// `local`/`cloud` values and is nil for an episode that never started.
    typealias Location = TranscriptionMode
    /// What the window displays: the shared location of its started episodes,
    /// `mixed` when they differ, or the stored mode when none recorded one.
    /// Computed only, never stored, so older builds still decode the ledger.
    enum DisplayMode: String, Equatable, Sendable {
        case local
        case cloud
        case mixed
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
        let location: TranscriptionMode?

        init(
            itemID: String, title: String, startedAt: Date? = nil, finishedAt: Date? = nil,
            outcome: Outcome, failureReason: String? = nil, transcriptionSeconds: Double? = nil,
            cloudExecutionSeconds: Double? = nil, estimatedUSD: Double? = nil,
            location: TranscriptionMode? = nil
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
            self.location = location
        }
    }
    var opening: Date
    var closedAt: Date?
    var transcriptionMode: TranscriptionMode
    var readinessSummary: String?
    var episodes: [Episode]
    /// The sealed membership of the opening, persisted so any writer -- another
    /// process, a relaunched writer or a late callback -- can close the record
    /// when the last distinct member reports a terminal outcome. `nil` means
    /// the membership is unknown and the window never closes on its own.
    var expectedMembers: [String]?
    /// The accurate end of the opening's saved Off-peak window, when it could
    /// be confirmed against the schedule. Used to retire unfinished records.
    var windowEndsAt: Date?

    /// The location the window displays, computed from its started episodes.
    var displayMode: DisplayMode {
        let locations = episodes.compactMap(\.location)
        if locations.contains(.local) && locations.contains(.cloud) { return .mixed }
        if let location = locations.first {
            return location == .cloud ? .cloud : .local
        }
        return transcriptionMode == .cloud ? .cloud : .local
    }

    init(
        opening: Date, closedAt: Date? = nil, transcriptionMode: TranscriptionMode = .local,
        readinessSummary: String? = nil, episodes: [Episode] = [],
        expectedMembers: [String]? = nil, windowEndsAt: Date? = nil
    ) {
        self.opening = opening
        self.closedAt = closedAt
        self.transcriptionMode = transcriptionMode
        self.readinessSummary = readinessSummary
        self.episodes = episodes
        self.expectedMembers = expectedMembers
        self.windowEndsAt = windowEndsAt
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
    static let maximumEpisodes = 4_096
    static let maximumExpectedMembers = 4_096
    /// Leave room under the existing file cap for the window metadata and
    /// at least the latest reported episode, even at maximum membership.
    private static let maximumExpectedMembersBytes = 192 * 1024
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

    /// Creates or resumes the record for one opening. A genuine opening also
    /// retires older unfinished sealed windows (see `reconcile`). A new record
    /// is Local unless a mode is given; a resumed record keeps its mode unless
    /// one is given, so a Cloud window is never reset to Local by a writer that
    /// does not know the mode.
    @discardableResult
    func open(
        opening: Date,
        now: Date = Date(),
        transcriptionMode: TranscriptionMode? = nil,
        readinessSummary: String? = nil,
        expectedMemberIDs: [String]? = nil,
        windowEndsAt: Date? = nil
    ) throws -> Record {
        guard Self.isFinite(opening), Self.isFinite(now),
              windowEndsAt.map(Self.isFinite) ?? true else {
            throw LedgerError.invalidRecord
        }
        let summary = readinessSummary.flatMap(Self.sanitizedSummary)
        let expected = try expectedMemberIDs.map(Self.validatedMembers)
        let result = try file.withLock { () -> (Record, Bool) in
            var records = try readRecordsForUpdate()
            // A future readiness check is not a genuine opening and cannot
            // supersede an unfinished record.
            _ = Self.reconcile(&records, now: now, currentOpening: opening <= now ? opening : nil)
            if let index = records.firstIndex(where: { Self.sameOpening($0.opening, opening) }) {
                if let transcriptionMode { records[index].transcriptionMode = transcriptionMode }
                if let summary { records[index].readinessSummary = summary }
                if let expected { records[index].expectedMembers = expected }
                if let windowEndsAt { records[index].windowEndsAt = windowEndsAt }
                let record = records[index]
                try persist(&records, now: now)
                return (record, false)
            }
            let record = Record(
                opening: opening, closedAt: nil, transcriptionMode: transcriptionMode ?? .local,
                readinessSummary: summary, episodes: [],
                expectedMembers: expected, windowEndsAt: windowEndsAt
            )
            records.append(record)
            try persist(&records, now: now)
            return (record, true)
        }
        let loggedMode = transcriptionMode.map { "mode=\($0.rawValue)" } ?? "mode=kept"
        if result.1 {
            Self.logger.notice(
                "window opened opening=\(opening.timeIntervalSince1970, privacy: .public) \(loggedMode, privacy: .public)"
            )
        } else {
            Self.logger.notice(
                "window resumed opening=\(opening.timeIntervalSince1970, privacy: .public) \(loggedMode, privacy: .public)"
            )
        }
        return result.0
    }

    /// Adds or updates one episode's terminal outcome. Once the record's own
    /// persisted sealed membership is fully present, the window closes in the
    /// same atomic write, whichever process wrote the last member.
    @discardableResult
    func recordEpisode(
        opening: Date,
        episode: Episode,
        now: Date = Date(),
        closeAt: Date? = nil,
        sealedBatchLedger: WiltedOffPeakLedger? = nil
    ) throws -> Record {
        let sanitized = try Self.sanitized(episode)
        guard Self.isFinite(opening), Self.isFinite(now),
              closeAt.map(Self.isFinite) ?? true else {
            throw LedgerError.invalidRecord
        }
        let result = try file.withLock { () -> (Record, Bool) in
            var records = try readRecordsForUpdate()
            _ = Self.restoreSealedMembership(
                from: sealedBatchLedger, opening: opening, records: &records
            )
            // Every outcome write is also a safe anchor to retire windows that
            // are reliably past their recorded end.
            _ = Self.reconcile(&records, now: now, currentOpening: nil)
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
            if records[index].closedAt == nil, let expected = records[index].expectedMembers {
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

    /// Closes only when the record exists, is still open, has a persisted
    /// sealed membership, and every sealed member has a terminal episode.
    @discardableResult
    func closeIfComplete(
        opening: Date,
        at date: Date = Date(),
        sealedBatchLedger: WiltedOffPeakLedger? = nil
    ) throws -> Record? {
        guard Self.isFinite(opening), Self.isFinite(date) else {
            throw LedgerError.invalidRecord
        }
        let result = try file.withLock { () -> (Record?, Bool) in
            var records = try readRecordsForUpdate()
            let restored = Self.restoreSealedMembership(
                from: sealedBatchLedger, opening: opening, records: &records
            )
            let reconciled = Self.reconcile(&records, now: date, currentOpening: nil)
            guard let index = records.firstIndex(where: { Self.sameOpening($0.opening, opening) }),
                  records[index].closedAt == nil,
                  let expected = records[index].expectedMembers else {
                if restored || reconciled { try persist(&records, now: date) }
                return (nil, false)
            }
            let present = Set(records[index].episodes.map(\.itemID))
            guard expected.allSatisfy(present.contains) else {
                if restored || reconciled { try persist(&records, now: date) }
                return (nil, false)
            }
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

    /// Retires unfinished sealed windows that can no longer run: those left
    /// behind by a newer genuine opening, and those reliably past their
    /// recorded window end. Members that never started get a typed skipped
    /// outcome and the missing rows are closed at the accurate window end when
    /// it is known. Recorded results are never rewritten, no preparation is
    /// fabricated, no work is replayed, and the still-current opening -- whose
    /// transfers may be active -- is never touched.
    private static func reconcile(
        _ records: inout [Record], now: Date, currentOpening: Date?
    ) -> Bool {
        var changed = false
        for index in records.indices {
            let record = records[index]
            guard record.closedAt == nil, let expected = record.expectedMembers else { continue }
            if let currentOpening, sameOpening(record.opening, currentOpening) { continue }
            let superseded = currentOpening.map { record.opening < $0 } ?? false
            let expired = record.windowEndsAt.map { now >= $0 } ?? false
            guard superseded || expired else { continue }
            let present = Set(record.episodes.map(\.itemID))
            let closedAt = record.windowEndsAt.map { min($0, now) } ?? now
            for memberID in expected where !present.contains(memberID) {
                guard records[index].episodes.count < maximumEpisodes else { break }
                records[index].episodes.append(Episode(
                    itemID: memberID, title: "", startedAt: nil, finishedAt: closedAt,
                    outcome: .skipped, failureReason: "not-started"
                ))
            }
            records[index].closedAt = closedAt
            changed = true
        }
        return changed
    }

    /// Restores a missing seal from the immutable batch while this ledger
    /// already holds the shared flock, preserving the existing record details.
    private static func restoreSealedMembership(
        from batchLedger: WiltedOffPeakLedger?, opening: Date, records: inout [Record]
    ) -> Bool {
        guard let batchLedger else { return false }
        do {
            guard let sealed = try batchLedger.sealedBatchWhileLocked(for: opening),
                  sealed.opening == opening, let members = sealed.members else { return false }
            let expected = try validatedMembers(members.map(\.episodeID))
            let windowEndsAt = WiltedOffPeakWindowWriters.windowEnd(
                opening: opening, window: sealed.window
            )
            if let index = records.firstIndex(where: { sameOpening($0.opening, opening) }) {
                guard records[index].closedAt == nil else { return false }
                var changed = false
                if let stored = records[index].expectedMembers {
                    guard stored == expected else { return false }
                } else {
                    records[index].expectedMembers = expected
                    changed = true
                }
                if records[index].windowEndsAt == nil, let windowEndsAt {
                    records[index].windowEndsAt = windowEndsAt
                    changed = true
                }
                return changed
            } else {
                records.append(Record(
                    opening: opening, expectedMembers: expected, windowEndsAt: windowEndsAt
                ))
            }
            return true
        } catch {
            logger.error("sealed batch membership recovery failed")
            return false
        }
    }

    /// Returns the bounded, validated sealed membership in caller order.
    private static func validatedMembers(_ memberIDs: [String]) throws -> [String] {
        guard memberIDs.count <= maximumExpectedMembers else { throw LedgerError.invalidRecord }
        var unique: [String] = []
        var seen = Set<String>()
        for memberID in memberIDs {
            guard validMemberID(memberID) else { throw LedgerError.invalidRecord }
            if seen.insert(memberID).inserted { unique.append(memberID) }
        }
        guard memberPayloadIsBounded(unique) else { throw LedgerError.invalidRecord }
        return unique
    }

    private static func validMemberIDs(_ memberIDs: [String]) -> Bool {
        guard memberIDs.count <= maximumExpectedMembers, memberPayloadIsBounded(memberIDs) else { return false }
        var seen = Set<String>()
        return memberIDs.allSatisfy { validMemberID($0) && seen.insert($0).inserted }
    }

    private static func memberPayloadIsBounded(_ memberIDs: [String]) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(memberIDs) else { return false }
        return data.count <= maximumExpectedMembersBytes
    }

    private static func validMemberID(_ memberID: String) -> Bool {
        !memberID.isEmpty
            && memberID.count <= maximumItemIDCharacters
            && !memberID.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            })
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
              record.windowEndsAt.map(isFinite) ?? true,
              (record.readinessSummary?.count ?? 0) <= maximumReadinessSummaryCharacters,
              record.expectedMembers.map(validMemberIDs) ?? true,
              record.episodes.count <= maximumEpisodes else { return false }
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
            estimatedUSD: episode.estimatedUSD,
            location: episode.location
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

/// Coordinates the foreground and after-Quit writers into one window record.
/// The sealed member list is persisted in the record itself, so the last
/// terminal outcome closes the window from any process without shared state.
@MainActor
enum WiltedOffPeakWindowWriters {
    static func admit(
        directory: URL,
        opening: Date,
        now: Date,
        memberIDs: [String],
        windowEndsAt: Date? = nil,
        readinessSummary: String? = nil
    ) async {
        let ledger = WiltedWindowLedger(directory: directory)
        do {
            _ = try await ledger.perform {
                try $0.open(
                    opening: opening, now: now, transcriptionMode: nil,
                    readinessSummary: readinessSummary,
                    expectedMemberIDs: memberIDs, windowEndsAt: windowEndsAt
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
        estimatedUSD: Double? = nil,
        location: WiltedWindowRecord.Location? = nil
    ) async {
        let episode = WiltedWindowRecord.Episode(
            itemID: itemID, title: title, startedAt: startedAt, finishedAt: finishedAt,
            outcome: outcome, failureReason: failureReason,
            transcriptionSeconds: transcriptionSeconds,
            cloudExecutionSeconds: cloudExecutionSeconds, estimatedUSD: estimatedUSD,
            location: location
        )
        let ledger = WiltedWindowLedger(directory: directory)
        let batchLedger = WiltedOffPeakLedger(directory: directory)
        do {
            _ = try await ledger.perform {
                try $0.recordEpisode(
                    opening: opening, episode: episode, now: finishedAt, closeAt: finishedAt,
                    sealedBatchLedger: batchLedger
                )
            }
        } catch {
            WiltedWindowLedger.logger.error("window record episode write failed")
        }
    }

    static func closeIfComplete(directory: URL, opening: Date, at date: Date) async {
        let ledger = WiltedWindowLedger(directory: directory)
        let batchLedger = WiltedOffPeakLedger(directory: directory)
        do {
            _ = try await ledger.perform {
                try $0.closeIfComplete(
                    opening: opening, at: date, sealedBatchLedger: batchLedger
                )
            }
        } catch {
            WiltedWindowLedger.logger.error("window record close failed")
        }
    }

    /// Returns the saved window's local closing instant using the scheduler's
    /// calendar rules, including daylight-saving transitions.
    nonisolated static func windowEnd(
        opening: Date, window: WiltedAutomationOffPeakWindow, calendar: Calendar = .current
    ) -> Date? {
        let startMinute = window.start.hour * 60 + window.start.minute
        let endMinute = window.end.hour * 60 + window.end.minute
        let openingDay = calendar.startOfDay(for: opening)
        let closingDay: Date
        if endMinute < startMinute {
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: openingDay) else { return nil }
            closingDay = nextDay
        } else {
            closingDay = openingDay
        }

        var components = DateComponents()
        components.hour = window.end.hour
        components.minute = window.end.minute
        components.second = 0
        components.nanosecond = 0
        let searchStart = closingDay.addingTimeInterval(-1)
        guard let candidate = calendar.nextDate(
            after: searchStart,
            matching: components,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        ), calendar.isDate(candidate, inSameDayAs: closingDay) else { return nil }

        guard WiltedOffPeakSchedule.currentOpening(for: window, at: candidate, calendar: calendar) != opening,
              WiltedOffPeakSchedule.currentOpening(
                for: window, at: candidate.addingTimeInterval(-1), calendar: calendar
              ) == opening else { return nil }
        return candidate
    }
}
