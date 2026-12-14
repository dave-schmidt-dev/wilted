import Darwin
import Foundation
import WiltedProducer

/// A process-owned advisory lock. Every descriptor is close-on-exec except
/// the installer's separately inherited descriptor, which is deliberately
/// kept alive by its caller while the replacement runs.
final class WiltedBackgroundFileLock: @unchecked Sendable {
    enum Acquisition {
        case acquired(WiltedBackgroundFileLock)
        case busy
    }

    private(set) var descriptor: Int32
    let url: URL

    private init(descriptor: Int32, url: URL) {
        self.descriptor = descriptor
        self.url = url
    }

    deinit { release() }

    static func acquire(
        directory: URL,
        name: String,
        nonblocking: Bool,
        shared: Bool = false
    ) throws -> Acquisition {
        guard !name.isEmpty, name == URL(fileURLWithPath: name).lastPathComponent else {
            throw WiltedBackgroundOwnerError.invalidLockName
        }
        let descriptor = Darwin.open(
            directory.appendingPathComponent(name).path,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            mode_t(S_IRUSR | S_IWUSR)
        )
        guard descriptor >= 0 else { throw WiltedBackgroundOwnerError.lockOpen(errno) }

        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFREG,
              metadata.st_uid == getuid() else {
            let code = errno
            Darwin.close(descriptor)
            throw WiltedBackgroundOwnerError.unsafeLock(code)
        }

        let operation = (shared ? LOCK_SH : LOCK_EX) | (nonblocking ? LOCK_NB : 0)
        guard flock(descriptor, operation) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            if nonblocking && (code == EWOULDBLOCK || code == EAGAIN) { return .busy }
            throw WiltedBackgroundOwnerError.lockAcquire(code)
        }
        return .acquired(WiltedBackgroundFileLock(
            descriptor: descriptor,
            url: directory.appendingPathComponent(name)
        ))
    }

    func release() {
        guard descriptor >= 0 else { return }
        _ = flock(descriptor, LOCK_UN)
        _ = Darwin.close(descriptor)
        descriptor = -1
    }
}

enum WiltedBackgroundOwnerError: Error, Equatable {
    case unavailableStateDirectory
    case invalidLockName
    case lockOpen(Int32)
    case unsafeLock(Int32)
    case lockAcquire(Int32)
    case readinessUnavailable
    case libraryUnavailable
    case ownerBusy
    case workerStateUncertain
}

/// Owns the same per-user library lock for the GUI and the one-shot helper.
/// A foreground open writes its handoff request before waiting, allowing a
/// cancellable background job to finish and relinquish ownership.
@MainActor
final class WiltedBackgroundOwner {
    static let libraryLockName = "background-library.lock"
    static let installationLockName = "background-install.lock"
    nonisolated static let foregroundIntentLockName = "background-foreground-intent.lock"
    nonisolated static let activeRunName = "background-active-run.json"

    let directory: URL
    private(set) var libraryLock: WiltedBackgroundFileLock?
    private(set) var installationLock: WiltedBackgroundFileLock?
    private(set) var foregroundIntentLock: WiltedBackgroundFileLock?
    private var workerLeaseConfigured = false

    init(directory: URL) { self.directory = directory }

    static func productionDirectory(fileManager: FileManager = .default) throws -> URL {
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw WiltedBackgroundOwnerError.unavailableStateDirectory
        }
        return support.appendingPathComponent("Wilted", isDirectory: true)
    }

    static func prepareDirectory(_ directory: URL, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var metadata = stat()
        guard lstat(directory.path, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFDIR,
              metadata.st_uid == getuid() else {
            throw WiltedBackgroundOwnerError.unavailableStateDirectory
        }
    }

    static func tryLibraryLock(in directory: URL) throws -> WiltedBackgroundFileLock? {
        switch try WiltedBackgroundFileLock.acquire(
            directory: directory, name: libraryLockName, nonblocking: true
        ) {
        case let .acquired(lock): lock
        case .busy: nil
        }
    }

    static func tryInstallationLock(in directory: URL) throws -> WiltedBackgroundFileLock? {
        switch try WiltedBackgroundFileLock.acquire(
            directory: directory, name: installationLockName, nonblocking: true
        ) {
        case let .acquired(lock): lock
        case .busy: nil
        }
    }

    nonisolated static func tryForegroundIntent(in directory: URL, shared: Bool) throws -> WiltedBackgroundFileLock? {
        switch try WiltedBackgroundFileLock.acquire(
            directory: directory,
            name: foregroundIntentLockName,
            nonblocking: true,
            shared: shared
        ) {
        case let .acquired(lock): lock
        case .busy: nil
        }
    }

    /// Called by the normal launch task before it touches the store. The loop
    /// awaits between tries, so the main run loop can continue drawing and
    /// processing callbacks while an older helper exits.
    func waitForForegroundOwnership(
        cancelled: @escaping @MainActor () -> Bool = { false },
        status: @escaping @MainActor (String?) -> Void = { _ in }
    ) async throws {
        if libraryLock != nil {
            try await waitForOldWorkerDrain()
            foregroundIntentLock?.release()
            foregroundIntentLock = nil
            return
        }
        try Self.prepareDirectory(directory)
        // The helper probes this same flock exclusively before admitting a
        // new job. A probe can win this tiny race, so retry the foreground's
        // durable shared intent instead of treating it as a startup failure.
        while foregroundIntentLock == nil && !cancelled() {
            foregroundIntentLock = try Self.tryForegroundIntent(in: directory, shared: true)
            if foregroundIntentLock == nil {
                let waiting = WiltedBackgroundHandoff.currentWaitingStatus(in: directory)
                status(waiting ?? "Wilted is waiting for the current library owner to finish.")
                try await Task.sleep(for: .milliseconds(25))
            }
        }
        guard foregroundIntentLock != nil else { throw CancellationError() }
        defer {
            if libraryLock == nil {
                foregroundIntentLock?.release()
                foregroundIntentLock = nil
            }
        }
        while !cancelled() {
            if let lock = try Self.tryLibraryLock(in: directory) {
                libraryLock = lock
                try await waitForOldWorkerDrain()
                foregroundIntentLock?.release()
                foregroundIntentLock = nil
                status(nil)
                return
            }
            let waiting = WiltedBackgroundHandoff.currentWaitingStatus(in: directory)
            status(waiting ?? "Wilted is waiting for the current library owner to finish.")
            try await Task.sleep(for: .milliseconds(150))
        }
        throw CancellationError()
    }

    private func waitForOldWorkerDrain() async throws {
        if !workerLeaseConfigured {
            BackgroundWorkerLease.configure(directory: directory)
            workerLeaseConfigured = true
        }
        while try BackgroundWorkerLease.isBusy(in: directory) {
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Background ownership must never wait behind the GUI or installer. Both
    /// locks are nonblocking and acquired before readiness or library access.
    func tryBackgroundOwnership() throws -> Bool {
        try Self.prepareDirectory(directory)
        guard let install = try Self.tryInstallationLock(in: directory) else { return false }
        guard let library = try Self.tryLibraryLock(in: directory) else {
            install.release()
            return false
        }
        installationLock = install
        libraryLock = library
        return true
    }

    /// Identifies the first contended lock after a nonblocking ownership loss.
    /// Probe locks are released before the caller starts its off-main waiter.
    func contendedBackgroundLockName() throws -> String? {
        try Self.prepareDirectory(directory)
        guard let install = try Self.tryInstallationLock(in: directory) else {
            return Self.installationLockName
        }
        defer { install.release() }
        guard let library = try Self.tryLibraryLock(in: directory) else {
            return Self.libraryLockName
        }
        library.release()
        return nil
    }

    func release() {
        libraryLock?.release()
        libraryLock = nil
        foregroundIntentLock?.release()
        foregroundIntentLock = nil
        installationLock?.release()
        installationLock = nil
    }
}
