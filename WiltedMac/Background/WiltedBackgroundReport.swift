import Darwin
import Foundation

/// A durable claim prevents the GUI and the after-quit helper from building
/// the same day's report after either process has started.
struct WiltedBackgroundReportClaims {
    private struct Claim: Codable {
        let dayKey: String
        let claimedAt: Date
    }

    private let directory: URL
    private let claimURL: URL
    private let lockURL: URL

    init(directory: URL) {
        self.directory = directory
        claimURL = directory.appendingPathComponent("morning-report-claim.json")
        lockURL = directory.appendingPathComponent("morning-report-claim.lock")
    }

    func claimedDay() throws -> String? {
        try withLock {
            guard FileManager.default.fileExists(atPath: claimURL.path) else { return nil }
            let data = try Data(contentsOf: claimURL)
            guard data.count <= 4_096 else { throw ClaimError.invalidData }
            return try JSONDecoder().decode(Claim.self, from: data).dayKey
        }
    }

    /// An alarm delayed by earlier work must not look like a missing run.
    /// A foreground owner may already have built it while the helper waited.
    func recordMissedIfUnclaimed(scheduled: Date, now: Date, legacyDay: String?) throws {
        guard now.timeIntervalSince(scheduled) > MorningReportSchedule.missedRunWindow else { return }
        let day = MorningReportSchedule.dayKey(scheduled, calendar: .current)
        guard legacyDay != day, try claimedDay() != day else { return }
        try WiltedBackgroundHistory(directory: directory).record(.init(
            kind: .report, title: "Daily report", startedAt: scheduled, finishedAt: now,
            outcome: .skipped, reason: .missedWindow, afterQuit: true
        ))
    }

    /// Atomically claims a day unless either the durable claim or legacy
    /// preference already records that day.
    func claim(dayKey: String, claimedAt: Date, legacyDay: String?) throws -> Bool {
        try withLock {
            if legacyDay == dayKey { return false }
            if FileManager.default.fileExists(atPath: claimURL.path) {
                let data = try Data(contentsOf: claimURL)
                guard data.count <= 4_096 else { throw ClaimError.invalidData }
                if try JSONDecoder().decode(Claim.self, from: data).dayKey == dayKey { return false }
            }
            let data = try JSONEncoder().encode(Claim(dayKey: dayKey, claimedAt: claimedAt))
            try WiltedBackgroundFile.write(data, to: claimURL)
            return true
        }
    }

    /// Explicit Build now still records the day before requesting report inputs.
    func forceClaim(dayKey: String, claimedAt: Date) throws {
        try withLock {
            let data = try JSONEncoder().encode(Claim(dayKey: dayKey, claimedAt: claimedAt))
            try WiltedBackgroundFile.write(data, to: claimURL)
        }
    }

    private func withLock<T>(_ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
                              mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private enum ClaimError: Error {
        case invalidData
    }
}
