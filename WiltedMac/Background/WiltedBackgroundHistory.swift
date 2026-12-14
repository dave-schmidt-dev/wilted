import Foundation
import Darwin
import os

/// Publish complete, owner-only snapshots to the foreground and helper.
enum WiltedBackgroundFile {
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryURL = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp"
        )
        let descriptor = Darwin.open(
            temporaryURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)
        )
        guard descriptor >= 0 else { throw posixError() }
        var removeTemporaryFile = true
        defer {
            _ = Darwin.close(descriptor)
            if removeTemporaryFile { _ = Darwin.unlink(temporaryURL.path) }
        }

        guard Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else { throw posixError() }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws in
            guard let baseAddress = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(descriptor, baseAddress.advanced(by: offset), bytes.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                guard written > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                offset += written
            }
        }
        guard Darwin.fsync(descriptor) == 0 else { throw posixError() }
        guard Darwin.rename(temporaryURL.path, url.path) == 0 else { throw posixError() }
        removeTemporaryFile = false
    }

    private static func posixError(_ code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}

/// A small, local-only journal of automatic preparation and report activity.
struct WiltedBackgroundHistory: Sendable {
    struct Event: Codable, Identifiable, Sendable {
        let id: UUID
        let kind: Kind
        let title: String?
        let startedAt: Date
        let finishedAt: Date?
        let outcome: Outcome
        let reason: Reason?
        let afterQuit: Bool

        init(
            id: UUID = UUID(), kind: Kind, title: String? = nil, startedAt: Date,
            finishedAt: Date? = nil, outcome: Outcome, reason: Reason? = nil, afterQuit: Bool = true
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.outcome = outcome
            self.reason = reason
            self.afterQuit = afterQuit
        }

        var displayTitle: String { WiltedBackgroundHistory.safeTitle(title) ?? kind.displayTitle }
        var displayOutcome: String { outcome.displayTitle }
        var displayReason: String? {
            if reason == .missedWindow, kind == .report { return "The Daily report was more than two hours late." }
            return reason?.displayTitle
        }
        var runModeTitle: String { afterQuit ? "After Quit" : "While open" }

        var durationTitle: String? {
            guard let finishedAt else { return nil }
            let seconds = max(0, Int(finishedAt.timeIntervalSince(startedAt).rounded()))
            if seconds < 60 { return "under a minute" }
            let minutes = seconds / 60
            if minutes < 60 { return "\(minutes) min" }
            let hours = minutes / 60
            let remainder = minutes % 60
            return remainder == 0 ? "\(hours) hr" : "\(hours) hr \(remainder) min"
        }
    }

    enum Kind: String, Codable, Sendable {
        case episode, report, schedule

        var displayTitle: String {
            switch self {
            case .episode: "Episode preparation"
            case .report: "Daily report"
            case .schedule: "Scheduled check"
            }
        }
    }

    enum Outcome: String, Codable, Sendable {
        case running, completed, skipped, failed, stopped, waiting, interrupted

        var displayTitle: String {
            switch self {
            case .running: "In progress"
            case .completed: "Finished"
            case .skipped: "Skipped"
            case .failed: "Needs attention"
            case .stopped: "Stopped"
            case .waiting: "Waiting"
            case .interrupted: "Interrupted"
            }
        }
    }

    enum Reason: String, Codable, Sendable {
        case outsideWindow, missedWindow, waitingForRetry, unavailable, needsApproval, missingAudio
        case held, withdrawn, changedOwner, notScheduled, serviceUnavailable, noReport, interrupted
        case storage, cancelled, stoppedByUser, previousRun, noWork, disabled, expired, invalidPolicy
        case limitReached, processingFailed, originalKept, historyRecovered, scheduleRecovered, scheduleUnavailable

        var displayTitle: String {
            switch self {
            case .outsideWindow: "Preparation resumes during Off-peak hours in Listening → Processing."
            case .missedWindow: "Saved time passed while Wilted was closed"
            case .scheduleRecovered: "Wilted saved the damaged schedule record and will check at the next Start."
            case .scheduleUnavailable: "Wilted could not save the check. Check available storage and reopen Wilted."
            case .waitingForRetry: "Open Wilted to check when the next retry will run."
            case .unavailable: "Make the required service available in Tools & Models."
            case .needsApproval: "Approve Wilted in System Settings → General → Login Items."
            case .missingAudio: "Download the episode in Wilted before preparing it."
            case .held: "Review the library change in Settings → Library & Sync."
            case .withdrawn: "Work was withdrawn"
            case .changedOwner: "Library owner changed"
            case .notScheduled: "Turn on Daily report or set Off-peak in Listening → Processing."
            case .serviceUnavailable: "Check Login Items or update Wilted."
            case .noReport: "Check Daily report, forecast, and headline settings in Feeds & Reports."
            case .interrupted: "Open Wilted to confirm it finished before choosing Retry."
            case .storage: "Check available storage, then reopen Wilted."
            case .cancelled: "No action needed. The run was cancelled."
            case .stoppedByUser: "Stopped by you"
            case .previousRun: "Check in Wilted before choosing Retry. Another run may still own this work."
            case .noWork: "No action needed. Wilted will check at the next saved time."
            case .disabled: "Turn on Run after quitting Wilted in Listening → Processing."
            case .expired: "Check that the saved request is still in Larder."
            case .invalidPolicy: "Review preparation settings in Listening → Processing."
            case .limitReached: "The daily work limit was reached. Try again tomorrow."
            case .processingFailed: "Review this item in Wilted, then choose Retry if needed."
            case .originalKept: "Original audio kept. Check the ad detection result in Wilted."
            case .historyRecovered: "Some older activity could not be read. New history starts here."
            }
        }
    }

    enum HistoryError: Error, Equatable {
        case unreadable, oversized, lockUnavailable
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

    private enum ReadFailure: Error {
        case malformed(FileIdentity), oversized(FileIdentity), unsafePath, io
    }

    private struct RecoveryRead {
        let events: [Event]
        let didRecover: Bool
    }

    private static let fileName = "background-processing-history.json"
    private static let lockName = "background-processing-history.lock"
    private static let maximumEvents = 256
    private static let maximumBytes = 128 * 1024
    private static let maximumTitleCharacters = 120
    private static let processLock = WiltedBackgroundHistoryProcessMutex()
    private static let logger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "BackgroundHistory")

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    /// Writes or replaces an event, pruning old rows and coalescing repeated skips.
    func record(_ event: Event) throws {
        let normalized = Self.normalized(event)
        do {
            try Self.withLock(directory: directory) {
                let loaded = try Self.readForRecovery(from: directory, afterQuit: normalized.afterQuit)
                var events = loaded.events
                let replacesRunning = events.contains { $0.id == normalized.id && $0.outcome == .running }
                if normalized.outcome == .skipped,
                   events.contains(where: { Self.isRepeatedSkip($0, normalized) }) {
                    guard replacesRunning || loaded.didRecover else { return }
                    if replacesRunning { events.removeAll { $0.id == normalized.id } }
                    try Self.write(Self.sorted(events), to: directory)
                    return
                }
                events.removeAll { $0.id == normalized.id }
                events.append(normalized)
                events = Self.sorted(events)
                try Self.write(events, to: directory)
            }
        } catch {
            Self.logger.error("Background processing history write failed")
            throw error
        }
    }

    /// Reads the newest events first. A malformed journal is preserved for diagnosis.
    func load() throws -> [Event] {
        try Self.withLock(directory: directory) {
            try Self.sorted(Self.read(from: directory).map(Self.normalized))
        }
    }

    /// Recovers only proven malformed ledgers and returns rows for ticket recovery.
    func loadForRecovery(afterQuit: Bool) throws -> [Event] {
        do {
            return try Self.withLock(directory: directory) {
                let loaded = try Self.readForRecovery(from: directory, afterQuit: afterQuit)
                if loaded.didRecover { try Self.write(Self.sorted(loaded.events), to: directory) }
                return Self.sorted(loaded.events)
            }
        } catch {
            Self.logger.error("Background processing history recovery failed")
            throw error
        }
    }

    /// Finishes abandoned foreground rows after the app has exclusive ownership and no process remains.
    func reconcileForegroundRuns(at now: Date) throws {
        do {
            try Self.withLock(directory: directory) {
                var events = try Self.read(from: directory)
                var changed = false
                events = events.map { event in
                    guard !event.afterQuit, event.outcome == .running else { return event }
                    changed = true
                    return Event(
                        id: event.id, kind: event.kind, title: event.title, startedAt: event.startedAt,
                        finishedAt: now, outcome: .interrupted, reason: .interrupted, afterQuit: false
                    )
                }
                if changed { try Self.write(Self.sorted(events), to: directory) }
            }
        } catch {
            Self.logger.error("Foreground processing history reconciliation failed")
            throw error
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func write(_ rows: [Event], to directory: URL) throws {
        var events = Array(sorted(rows).prefix(maximumEvents))
        let encoder = encoder()
        var data = try encoder.encode(events)
        while data.count > maximumBytes, events.count > 1 {
            events.removeLast()
            data = try encoder.encode(events)
        }
        guard data.count <= maximumBytes else { throw HistoryError.oversized }
        let fileURL = directory.appendingPathComponent(fileName)
        try WiltedBackgroundFile.write(data, to: fileURL)
    }

    private static func read(from directory: URL) throws -> [Event] {
        do { return try readStrict(from: directory) }
        catch let failure as ReadFailure { throw historyError(for: failure) }
    }

    private static func readForRecovery(from directory: URL, afterQuit: Bool) throws -> RecoveryRead {
        do {
            return RecoveryRead(events: try readStrict(from: directory), didRecover: false)
        } catch ReadFailure.malformed(let identity) {
            try quarantineCorruptFile(in: directory, expected: identity)
        } catch ReadFailure.oversized(let identity) {
            try quarantineCorruptFile(in: directory, expected: identity)
        } catch let failure as ReadFailure {
            throw historyError(for: failure)
        }
        let recovery = Event(
            kind: .schedule, title: "Processing history reset", startedAt: Date(), outcome: .completed,
            reason: .historyRecovered, afterQuit: afterQuit
        )
        return RecoveryRead(events: [recovery], didRecover: true)
    }

    private static func readStrict(from directory: URL) throws -> [Event] {
        let url = directory.appendingPathComponent(fileName)
        var pathInfo = stat()
        let pathStatus = url.path.withCString { Darwin.lstat($0, &pathInfo) }
        if pathStatus != 0 {
            if errno == ENOENT { return [] }
            throw ReadFailure.io
        }
        guard (pathInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), pathInfo.st_nlink == 1 else {
            throw ReadFailure.unsafePath
        }
        let pathIdentity = FileIdentity(pathInfo)
        guard pathIdentity.size <= Int64(maximumBytes) else { throw ReadFailure.oversized(pathIdentity) }

        let descriptor = url.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            if errno == ELOOP { throw ReadFailure.unsafePath }
            throw ReadFailure.io
        }
        defer { _ = Darwin.close(descriptor) }

        var openedInfo = stat()
        guard Darwin.fstat(descriptor, &openedInfo) == 0 else { throw ReadFailure.io }
        guard (openedInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), openedInfo.st_nlink == 1 else {
            throw ReadFailure.unsafePath
        }
        let openedIdentity = FileIdentity(openedInfo)
        guard openedIdentity == pathIdentity else { throw ReadFailure.io }
        guard openedIdentity.size <= Int64(maximumBytes) else { throw ReadFailure.oversized(openedIdentity) }

        var data = Data()
        data.reserveCapacity(Int(openedIdentity.size))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= maximumBytes {
            let remaining = maximumBytes + 1 - data.count
            let count = buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Int in
                guard let baseAddress = bytes.baseAddress else { return 0 }
                return Darwin.read(descriptor, baseAddress, min(bytes.count, remaining))
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw ReadFailure.io
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        if data.count > maximumBytes {
            var currentInfo = stat()
            guard Darwin.fstat(descriptor, &currentInfo) == 0 else { throw ReadFailure.io }
            let currentIdentity = FileIdentity(currentInfo)
            guard (currentInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), currentInfo.st_nlink == 1 else {
                throw ReadFailure.unsafePath
            }
            throw ReadFailure.oversized(currentIdentity)
        }
        do {
            let events = try decoder().decode([Event].self, from: data)
            return Array(events.prefix(maximumEvents)).map(normalized)
        } catch {
            throw ReadFailure.malformed(openedIdentity)
        }
    }

    private static func historyError(for failure: ReadFailure) -> HistoryError {
        if case .oversized = failure { return .oversized }
        return .unreadable
    }

    private static func quarantineCorruptFile(in directory: URL, expected: FileIdentity) throws {
        let sourceURL = directory.appendingPathComponent(fileName)
        var pathInfo = stat()
        guard sourceURL.path.withCString({ Darwin.lstat($0, &pathInfo) }) == 0 else {
            throw HistoryError.unreadable
        }
        guard (pathInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), pathInfo.st_nlink == 1,
              FileIdentity(pathInfo) == expected else { throw HistoryError.unreadable }

        let descriptor = sourceURL.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw HistoryError.unreadable }
        defer { _ = Darwin.close(descriptor) }
        var openedInfo = stat()
        guard Darwin.fstat(descriptor, &openedInfo) == 0,
              (openedInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), openedInfo.st_nlink == 1,
              FileIdentity(openedInfo) == expected,
              Darwin.fchmod(descriptor, mode_t(0o600)) == 0 else { throw HistoryError.unreadable }

        for _ in 0..<4 {
            let destination = directory.appendingPathComponent("\(fileName).recovered-\(UUID().uuidString)")
            let result = sourceURL.path.withCString { source in
                destination.path.withCString { target in
                    Darwin.renamex_np(source, target, UInt32(RENAME_EXCL))
                }
            }
            if result == 0 { return }
            if errno != EEXIST { throw HistoryError.unreadable }
        }
        throw HistoryError.unreadable
    }

    private static func normalized(_ event: Event) -> Event {
        Event(
            id: event.id, kind: event.kind, title: safeTitle(event.title), startedAt: event.startedAt,
            finishedAt: event.finishedAt, outcome: event.outcome, reason: event.reason, afterQuit: event.afterQuit
        )
    }

    private static func safeTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        var clean = String.UnicodeScalarView()
        for scalar in title.unicodeScalars where !CharacterSet.controlCharacters.contains(scalar) {
            clean.append(scalar)
        }
        var result = String(clean).trimmingCharacters(in: .whitespacesAndNewlines)
        for pattern in ["(?i)\\b(?:https?://|www\\.)\\S+", "(?:file://|/Users/|/private/)\\S+"] {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = expression.stringByReplacingMatches(in: result, range: range, withTemplate: "[link removed]")
        }
        result = String(result.prefix(maximumTitleCharacters))
        return result.isEmpty ? nil : result
    }

    private static func sorted(_ events: [Event]) -> [Event] {
        events.sorted {
            if $0.startedAt != $1.startedAt { return $0.startedAt > $1.startedAt }
            return $0.id.uuidString > $1.id.uuidString
        }
    }

    private static func isRepeatedSkip(_ prior: Event, _ next: Event) -> Bool {
        prior.outcome == .skipped && prior.kind == next.kind && prior.reason == next.reason
            && prior.displayTitle == next.displayTitle && prior.afterQuit == next.afterQuit
            && Calendar.current.isDate(prior.startedAt, inSameDayAs: next.startedAt)
    }

    private static func withLock<Value>(directory: URL, operation: () throws -> Value) throws -> Value {
        let deadline = DispatchTime.now().uptimeNanoseconds + 25_000_000
        while !processLock.tryLock() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw HistoryError.lockUnavailable }
            _ = Darwin.usleep(500)
        }
        defer { processLock.unlock() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent(lockName)
        let descriptor = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw HistoryError.lockUnavailable }
        defer { Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EAGAIN || errno == EINTR,
                  DispatchTime.now().uptimeNanoseconds < deadline else { throw HistoryError.lockUnavailable }
            _ = Darwin.usleep(500)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try operation()
    }
}

private final class WiltedBackgroundHistoryProcessMutex: @unchecked Sendable {
    private let mutex = NSLock()

    func tryLock() -> Bool { mutex.try() }
    func unlock() { mutex.unlock() }
}
