import Foundation

/// Another process (or run) holds the Cloud job lock and did not let go within
/// the wait limit. The episode stays queued and tries again later; nothing was
/// reserved or started.
struct WiltedCloudJobBusy: Error, Equatable, LocalizedError, Sendable {
    /// Plain and bounded, so it is safe in the window record.
    static let reason = "Another Cloud job is running"

    var errorDescription: String? { Self.reason }
}

/// A cross-process lock held for the whole of one Cloud job: from before its
/// spend reservation until the reservation is concluded. The app and the
/// after-Quit helper take the same `cloud-job.lock` (beside `cloud-spend.lock`)
/// so two processes never run Cloud jobs at once, which keeps a settlement from
/// racing the other process's worst-case reservation.
///
/// The lock is an advisory `flock`, so it is released when the holder calls
/// `release()`, when the object is freed, or when its process exits.
final class WiltedCloudJobLock: @unchecked Sendable {
    static let lockName = "cloud-job.lock"
    /// The longest a caller waits for the lock. Never unbounded.
    static let waitLimit: TimeInterval = 10
    static let pollInterval: Duration = .milliseconds(100)

    private let lock = NSLock()
    private var held: WiltedBackgroundFileLock?

    private init(_ held: WiltedBackgroundFileLock) { self.held = held }

    /// Takes the lock, polling without blocking a thread, and gives up with
    /// `WiltedCloudJobBusy` once `waitLimit` seconds have passed. A state
    /// directory that cannot hold the lock file throws that file error.
    static func acquire(
        directory: URL, waitLimit: TimeInterval = WiltedCloudJobLock.waitLimit,
        pollInterval: Duration = WiltedCloudJobLock.pollInterval
    ) async throws -> WiltedCloudJobLock {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(waitLimit))
        while true {
            try Task.checkCancellation()
            switch try WiltedBackgroundFileLock.acquire(directory: directory, name: lockName, nonblocking: true) {
            case let .acquired(held):
                return WiltedCloudJobLock(held)
            case .busy:
                guard clock.now < deadline else { throw WiltedCloudJobBusy() }
                try await Task.sleep(for: pollInterval)
            }
        }
    }

    /// Lets go of the lock. Safe to call more than once.
    func release() {
        lock.withLock {
            held?.release()
            held = nil
        }
    }

    var isHeld: Bool { lock.withLock { held != nil } }

    deinit { release() }
}
