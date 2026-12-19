import Darwin
import Foundation

/// Errors shared by the small cross-process JSON ledgers.
enum WiltedLockedFileError: Error, Equatable {
    case lockUnavailable
    case unreadable
    case unsafeFile
    case oversized
    case invalidRecord
}

/// One atomic, owner-only JSON file guarded by the batch ledger's
/// cross-process lock semantics: a non-blocking flock with a 250 ms wait per
/// attempt and three outer attempts before an explicit failure.
struct WiltedLockedFile: Sendable {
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

    private final class ProcessMutex: @unchecked Sendable {
        private let mutex = NSLock()

        func tryLock() -> Bool { mutex.try() }
        func unlock() { mutex.unlock() }
    }

    static let lockTimeoutNanoseconds: UInt64 = 250_000_000
    private static let processLock = ProcessMutex()

    let directory: URL
    let fileName: String
    let lockName: String
    let maximumBytes: Int

    init(directory: URL, fileName: String, lockName: String, maximumBytes: Int) {
        self.directory = directory
        self.fileName = fileName
        self.lockName = lockName
        self.maximumBytes = maximumBytes
    }

    var fileURL: URL { directory.appendingPathComponent(fileName) }

    /// Keep the file lock wait off the main thread. Retry only lock contention
    /// for this same operation, matching `WiltedOffPeakLedger.perform`.
    func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (Self) throws -> Value
    ) async throws -> Value {
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                return try await Task.detached(priority: .utility) { try operation(self) }.value
            } catch WiltedLockedFileError.lockUnavailable {
                guard attempt < 2 else { throw WiltedLockedFileError.lockUnavailable }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        throw WiltedLockedFileError.lockUnavailable
    }

    /// Runs `operation` while holding the in-process mutex and the non-blocking
    /// cross-process flock. `operation` is responsible for reading and writing
    /// through this helper, which keeps the read-modify-write atomic.
    func withLock<Value>(_ operation: () throws -> Value) throws -> Value {
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.lockTimeoutNanoseconds
        while !Self.processLock.tryLock() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                throw WiltedLockedFileError.lockUnavailable
            }
            _ = Darwin.usleep(500)
        }
        defer { Self.processLock.unlock() }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw WiltedLockedFileError.unreadable
        }
        while true {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                throw WiltedLockedFileError.lockUnavailable
            }
            switch try acquireLock() {
            case .acquired(let fileLock):
                defer { fileLock.release() }
                return try operation()
            case .busy:
                _ = Darwin.usleep(500)
            }
        }
    }

    private func acquireLock() throws -> WiltedBackgroundFileLock.Acquisition {
        do {
            return try WiltedBackgroundFileLock.acquire(
                directory: directory, name: lockName, nonblocking: true
            )
        } catch {
            throw WiltedLockedFileError.lockUnavailable
        }
    }

    /// Returns true when the file exists as a private regular file, false when
    /// it does not exist. Anything else throws `unsafeFile`.
    func existsSafely() throws -> Bool {
        var pathInfo = stat()
        let status = fileURL.path.withCString { Darwin.lstat($0, &pathInfo) }
        guard status == 0 else {
            if errno == ENOENT { return false }
            throw WiltedLockedFileError.unreadable
        }
        guard Self.isSafe(pathInfo) else { throw WiltedLockedFileError.unsafeFile }
        return true
    }

    /// Reads the bounded file through a no-follow descriptor, or returns nil
    /// when it does not exist.
    func read() throws -> Data? {
        var pathInfo = stat()
        let pathStatus = fileURL.path.withCString { Darwin.lstat($0, &pathInfo) }
        if pathStatus != 0 {
            if errno == ENOENT { return nil }
            throw WiltedLockedFileError.unreadable
        }
        guard Self.isSafe(pathInfo) else { throw WiltedLockedFileError.unsafeFile }
        let pathIdentity = FileIdentity(pathInfo)
        guard pathIdentity.size <= Int64(maximumBytes) else {
            throw WiltedLockedFileError.oversized
        }

        let descriptor = fileURL.path.withCString {
            Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            if errno == ELOOP { throw WiltedLockedFileError.unsafeFile }
            throw WiltedLockedFileError.unreadable
        }
        defer { _ = Darwin.close(descriptor) }

        var openedInfo = stat()
        guard Darwin.fstat(descriptor, &openedInfo) == 0 else {
            throw WiltedLockedFileError.unreadable
        }
        guard Self.isSafe(openedInfo) else { throw WiltedLockedFileError.unsafeFile }
        let openedIdentity = FileIdentity(openedInfo)
        guard openedIdentity == pathIdentity else { throw WiltedLockedFileError.unreadable }
        guard openedIdentity.size <= Int64(maximumBytes) else {
            throw WiltedLockedFileError.oversized
        }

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
                throw WiltedLockedFileError.unreadable
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard data.count <= maximumBytes else { throw WiltedLockedFileError.oversized }
        return data
    }

    /// Atomically replaces the file with the supplied owner-only bytes.
    func write(_ data: Data) throws {
        guard data.count <= maximumBytes else { throw WiltedLockedFileError.oversized }
        do {
            try WiltedBackgroundFile.write(data, to: fileURL)
        } catch {
            throw WiltedLockedFileError.unreadable
        }
    }

    private static func isSafe(_ info: stat) -> Bool {
        (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
            && info.st_nlink == 1
            && info.st_uid == getuid()
            && (info.st_mode & mode_t(0o777)) == mode_t(0o600)
    }
}
