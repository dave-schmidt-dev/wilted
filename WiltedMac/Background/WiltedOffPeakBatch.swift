import Darwin
import Foundation

/// The frozen membership decision for one local Off-peak opening.
struct WiltedOffPeakBatch: Codable, Equatable, Sendable {
    struct Member: Codable, Equatable, Sendable {
        let episodeID: String
        let requestSequence: Int
        let attemptCount: Int
        let contentHash: String

        init(episodeID: String, requestSequence: Int, attemptCount: Int, contentHash: String) {
            self.episodeID = episodeID
            self.requestSequence = requestSequence
            self.attemptCount = attemptCount
            self.contentHash = contentHash
        }
    }

    let opening: Date
    let window: WiltedAutomationOffPeakWindow
    /// `nil` is pending evaluation; an empty array is a sealed empty day.
    let members: [Member]?

    init(opening: Date, window: WiltedAutomationOffPeakWindow, members: [Member]?) {
        self.opening = opening
        self.window = window
        self.members = members
    }
}

/// Stores one immutable membership decision per local Off-peak start date.
struct WiltedOffPeakLedger: Sendable {
    enum LedgerError: Error, Equatable {
        case lockUnavailable
        case unreadable
        case unsafeFile
        case oversized
        case invalidRecord
    }

    private struct FileIdentity: Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init(_ info: stat) {
            device = Int64(info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
            changedSeconds = Int64(info.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        }
    }

    private struct PersistedBatch: Codable {
        let batch: WiltedOffPeakBatch
        let localDateKey: String
        let timeZoneIdentifier: String
        let utcOffsetSeconds: Int

        init(batch: WiltedOffPeakBatch, calendar: Calendar) {
            self.batch = batch
            localDateKey = WiltedOffPeakLedger.localDateKey(for: batch.opening, calendar: calendar)
            timeZoneIdentifier = calendar.timeZone.identifier
            utcOffsetSeconds = calendar.timeZone.secondsFromGMT(for: batch.opening)
        }

        init(
            batch: WiltedOffPeakBatch,
            localDateKey: String,
            timeZoneIdentifier: String,
            utcOffsetSeconds: Int
        ) {
            self.batch = batch
            self.localDateKey = localDateKey
            self.timeZoneIdentifier = timeZoneIdentifier
            self.utcOffsetSeconds = utcOffsetSeconds
        }

        func calendar(basedOn calendar: Calendar) -> Calendar? {
            guard let timeZone = TimeZone(identifier: timeZoneIdentifier),
                  timeZone.secondsFromGMT(for: batch.opening) == utcOffsetSeconds else { return nil }
            var result = calendar
            result.timeZone = timeZone
            return result
        }
    }

    private final class ProcessMutex: @unchecked Sendable {
        private let mutex = NSLock()

        func tryLock() -> Bool { mutex.try() }
        func unlock() { mutex.unlock() }
    }

    private static let fileName = "off-peak-batch.json"
    private static let lockName = "off-peak-batch.lock"
    private static let maximumBytes = 4 * 1024 * 1024
    private static let maximumMembers = 4_096
    private static let maximumIdentityCharacters = 256
    private static let lockTimeoutNanoseconds: UInt64 = 250_000_000
    private static let processLock = ProcessMutex()

    private let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// Keep the file lock wait off the UI thread. Retry only contention for
    /// this same operation, never the episode selection or processing.
    func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (Self) throws -> Value
    ) async throws -> Value {
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                return try await Task.detached(priority: .utility) { try operation(self) }.value
            } catch LedgerError.lockUnavailable where attempt < 2 {
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        throw LedgerError.lockUnavailable
    }

    /// Reads a sealed batch while the caller holds the shared
    /// `off-peak-batch.lock`. This deliberately does not acquire another lock.
    func sealedBatchWhileLocked(for opening: Date, calendar: Calendar = .current) throws -> WiltedOffPeakBatch? {
        guard opening.timeIntervalSinceReferenceDate.isFinite,
              let record = try readRecord(calendar: calendar),
              record.batch.opening == opening,
              record.batch.members != nil else { return nil }
        return record.batch
    }

    /// Only a real alarm can retire a damaged day. A read or launch never
    /// changes the record, and recovery never replays uncertain work.
    func signalAtAlarm(
        opening: Date,
        window: WiltedAutomationOffPeakWindow,
        now: Date,
        afterQuit: Bool,
        calendar: Calendar = .current
    ) async throws -> WiltedOffPeakBatch? {
        let batch: WiltedOffPeakBatch?
        do {
            batch = try await perform { ledger in
                try ledger.signal(
                    opening: opening, window: window, now: now, calendar: calendar,
                    recoverForAlarmAfterQuit: afterQuit
                )
            }
        } catch {
            if !(error is CancellationError) {
                try? recordSkipped(opening: opening, now: now, afterQuit: afterQuit, reason: .scheduleUnavailable)
            }
            throw error
        }
        if let batch {
            // Batch admission also opens the matching window record for the
            // after-Quit path; the batch lock is already released here.
            _ = try? await WiltedWindowLedger(directory: directory).perform {
                try $0.open(opening: batch.opening, now: now, transcriptionMode: .local)
            }
        }
        return batch
    }

    private func recordSkipped(
        opening: Date, now: Date, afterQuit: Bool, reason: WiltedBackgroundHistory.Reason
    ) throws {
        try WiltedBackgroundHistory(directory: directory).record(.init(
            kind: .schedule, title: "Off-peak check", startedAt: opening,
            finishedAt: now, outcome: .skipped, reason: reason, afterQuit: afterQuit
        ))
    }

    /// Reads only the active opening for the supplied settings.
    func current(
        window: WiltedAutomationOffPeakWindow,
        now: Date,
        calendar: Calendar = .current
    ) throws -> WiltedOffPeakBatch? {
        // Avoid making a lock file, or a batch, on a read when this ledger has never existed.
        var pathInfo = stat()
        let filePath = fileURL.path
        guard filePath.withCString({ Darwin.lstat($0, &pathInfo) }) == 0 else {
            if errno == ENOENT { return nil }
            throw LedgerError.unreadable
        }

        return try withLock {
            guard let record = try readRecord(calendar: calendar), record.batch.window == window,
                  let storedCalendar = record.calendar(basedOn: calendar),
                  WiltedOffPeakSchedule.currentOpening(
                    for: window, at: now, calendar: storedCalendar
                  ) == record.batch.opening else { return nil }
            return record.batch
        }
    }

    /// Records only an actual, still-active opening; repeated signals never expand it.
    @discardableResult
    func signal(
        opening: Date,
        window: WiltedAutomationOffPeakWindow,
        now: Date,
        calendar: Calendar = .current,
        recoverForAlarmAfterQuit: Bool? = nil
    ) throws -> WiltedOffPeakBatch? {
        let batch: WiltedOffPeakBatch? = try withLock {
            let previous: PersistedBatch?
            do {
                previous = try readRecord(calendar: calendar)
            } catch let error as LedgerError {
                guard error == .invalidRecord || error == .oversized,
                      let afterQuit = recoverForAlarmAfterQuit,
                      WiltedOffPeakSchedule.currentOpening(
                        for: window, at: now, calendar: calendar
                      ) == opening else { throw error }
                // readRecord verified a private regular file. Preserve its bytes
                // before replacing it atomically, with no missing-record gap.
                let backup = directory.appendingPathComponent("off-peak-batch-damaged-\(UUID().uuidString).json")
                try FileManager.default.copyItem(at: fileURL, to: backup)
                let skipped = WiltedOffPeakBatch(opening: opening, window: window, members: [])
                try write(PersistedBatch(batch: skipped, calendar: calendar), calendar: calendar)
                try recordSkipped(opening: opening, now: now, afterQuit: afterQuit, reason: .scheduleRecovered)
                return skipped
            }
            if let prior = previous {
                guard let priorCalendar = prior.calendar(basedOn: calendar) else { throw LedgerError.invalidRecord }
                if prior.batch.opening == opening, prior.batch.window == window,
                   WiltedOffPeakSchedule.currentOpening(
                    for: window, at: now, calendar: priorCalendar
                   ) == opening {
                    return prior.batch
                }
                guard WiltedOffPeakSchedule.currentOpening(
                    for: window, at: now, calendar: calendar
                ) == opening else { return nil }
                let openingKey = Self.localDateKey(for: opening, calendar: calendar)
                guard openingKey != prior.localDateKey, opening > prior.batch.opening else { return nil }
            } else {
                guard WiltedOffPeakSchedule.currentOpening(
                    for: window, at: now, calendar: calendar
                ) == opening else { return nil }
            }

            let batch = WiltedOffPeakBatch(opening: opening, window: window, members: nil)
            try write(PersistedBatch(batch: batch, calendar: calendar), calendar: calendar)
            return batch
        }
        return batch
    }

    /// Seals one exact pending opening. `[]` permanently records an empty day.
    @discardableResult
    func seal(
        opening: Date,
        window: WiltedAutomationOffPeakWindow,
        members: [WiltedOffPeakBatch.Member],
        now: Date,
        calendar: Calendar = .current
    ) throws -> Bool {
        guard Self.validMembers(members) else { return false }

        let sealed: Bool = try withLock {
            guard let pending = try readRecord(calendar: calendar), pending.batch.opening == opening,
                  pending.batch.window == window, pending.batch.members == nil,
                  let storedCalendar = pending.calendar(basedOn: calendar),
                  WiltedOffPeakSchedule.currentOpening(
                    for: window, at: now, calendar: storedCalendar
                  ) == opening else { return false }
            let sealed = WiltedOffPeakBatch(opening: opening, window: window, members: members)
            try write(PersistedBatch(
                batch: sealed, localDateKey: pending.localDateKey,
                timeZoneIdentifier: pending.timeZoneIdentifier, utcOffsetSeconds: pending.utcOffsetSeconds
            ), calendar: calendar)
            return true
        }
        if sealed, members.isEmpty {
            // An empty sealed opening closes its window record at once.
            _ = try? WiltedWindowLedger(directory: directory).close(opening: opening, at: now)
        }
        return sealed
    }

    private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    private func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.lockTimeoutNanoseconds
        while !Self.processLock.tryLock() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw LedgerError.lockUnavailable }
            _ = Darwin.usleep(500)
        }
        defer { Self.processLock.unlock() }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw LedgerError.unreadable
        }
        while true {
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw LedgerError.lockUnavailable }
            switch try WiltedBackgroundFileLock.acquire(
                directory: directory, name: Self.lockName, nonblocking: true
            ) {
            case .acquired(let fileLock):
                defer { fileLock.release() }
                return try operation()
            case .busy:
                _ = Darwin.usleep(500)
            }
        }
    }

    private func readRecord(calendar: Calendar) throws -> PersistedBatch? {
        var pathInfo = stat()
        let pathStatus = fileURL.path.withCString { Darwin.lstat($0, &pathInfo) }
        if pathStatus != 0 {
            if errno == ENOENT { return nil }
            throw LedgerError.unreadable
        }
        guard Self.isSafe(pathInfo) else { throw LedgerError.unsafeFile }
        let pathIdentity = FileIdentity(pathInfo)
        guard pathIdentity.size <= Int64(Self.maximumBytes) else { throw LedgerError.oversized }

        let descriptor = fileURL.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else {
            if errno == ELOOP { throw LedgerError.unsafeFile }
            throw LedgerError.unreadable
        }
        defer { _ = Darwin.close(descriptor) }

        var openedInfo = stat()
        guard Darwin.fstat(descriptor, &openedInfo) == 0 else { throw LedgerError.unreadable }
        guard Self.isSafe(openedInfo) else { throw LedgerError.unsafeFile }
        let openedIdentity = FileIdentity(openedInfo)
        guard openedIdentity == pathIdentity else { throw LedgerError.unreadable }
        guard openedIdentity.size <= Int64(Self.maximumBytes) else { throw LedgerError.oversized }

        var data = Data()
        data.reserveCapacity(Int(openedIdentity.size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= Self.maximumBytes {
            let remaining = Self.maximumBytes + 1 - data.count
            let count = buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Int in
                guard let baseAddress = bytes.baseAddress else { return 0 }
                return Darwin.read(descriptor, baseAddress, min(bytes.count, remaining))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw LedgerError.unreadable
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= Self.maximumBytes else { throw LedgerError.oversized }

        do {
            let record = try JSONDecoder().decode(PersistedBatch.self, from: data)
            guard Self.valid(record, calendar: calendar) else { throw LedgerError.invalidRecord }
            return record
        } catch let error as LedgerError {
            throw error
        } catch {
            throw LedgerError.invalidRecord
        }
    }

    private func write(_ record: PersistedBatch, calendar: Calendar) throws {
        guard Self.valid(record, calendar: calendar) else { throw LedgerError.invalidRecord }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(record)
        } catch {
            throw LedgerError.invalidRecord
        }
        guard data.count <= Self.maximumBytes else { throw LedgerError.oversized }
        try WiltedBackgroundFile.write(data, to: fileURL)
    }

    private static func valid(_ record: PersistedBatch, calendar: Calendar) -> Bool {
        guard record.batch.opening.timeIntervalSinceReferenceDate.isFinite,
              record.localDateKey.count <= 128, !record.localDateKey.isEmpty,
              record.timeZoneIdentifier.count <= maximumIdentityCharacters,
              !record.timeZoneIdentifier.isEmpty,
              (-86_400...86_400).contains(record.utcOffsetSeconds),
              validMembers(record.batch.members),
              let storedCalendar = record.calendar(basedOn: calendar) else { return false }
        return localDateKey(for: record.batch.opening, calendar: storedCalendar) == record.localDateKey
            && WiltedOffPeakSchedule.currentOpening(
                for: record.batch.window, at: record.batch.opening, calendar: storedCalendar
            ) == record.batch.opening
    }

    private static func validMembers(_ members: [WiltedOffPeakBatch.Member]?) -> Bool {
        guard let members else { return true }
        guard members.count <= maximumMembers else { return false }
        var seen = Set<String>()
        for member in members {
            guard !member.episodeID.isEmpty,
                  member.episodeID.count <= maximumIdentityCharacters,
                  !member.episodeID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  member.requestSequence >= 0,
                  member.attemptCount >= 0,
                  !member.contentHash.isEmpty,
                  member.contentHash.count <= maximumIdentityCharacters,
                  !member.contentHash.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  seen.insert("\(member.episodeID)\u{0}\(member.requestSequence)").inserted else { return false }
        }
        return true
    }

    private static func localDateKey(for date: Date, calendar: Calendar) -> String {
        // Changing the preferred display calendar must not invalidate yesterday's receipt.
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.era, .year, .month, .day], from: date)
        return "\(parts.era ?? 0)-\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private static func isSafe(_ info: stat) -> Bool {
        (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
            && info.st_nlink == 1
            && info.st_uid == getuid()
            && (info.st_mode & mode_t(0o777)) == mode_t(0o600)
    }
}
