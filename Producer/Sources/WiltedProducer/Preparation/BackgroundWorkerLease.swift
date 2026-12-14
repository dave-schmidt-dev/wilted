import Darwin
import Foundation

/// Tracks configured preparation subprocess groups across owner-process exits.
///
/// A lease is written before the runner sends request input. Its generation
/// record remains until the worker's process group has drained, including any
/// descendants. This type never signals a process.
public enum BackgroundWorkerLease {
    private static let configuration = Configuration()
    private static let interlockAccessLock = NSLock()
    private static let recordLimit = 4_096

    /// Sets the per-library root used by subsequent subprocess launches.
    public static func configure(directory: URL) {
        configuration.set(directory.standardizedFileURL.resolvingSymlinksInPath())
    }

    /// Clears process-wide state between isolated unit tests.
    static func resetConfigurationForTesting() {
        configuration.set(nil)
    }

    /// Reports whether a previously leased worker group is still present.
    ///
    /// Stale generation files are removed only after the recorded group is
    /// affirmatively absent. Interlock and process-lookup errors fail closed.
    public static func isBusy(in directory: URL) throws -> Bool {
        try withSerializedInterlockAccess {
            guard let interlock = try Interlock(directory: directory, create: false) else { return false }
            guard try interlock.lockNonblocking() else { return true }
            return try scan(interlock)
        }
    }

    /// A published, generation-specific lease owned by one launched child.
    struct Token: Sendable {
        fileprivate let directory: URL
        fileprivate let generation: String
        fileprivate let processGroup: Int32
    }

    /// Publishes the child identity before any request bytes are sent.
    /// Unconfigured callers retain their original behavior.
    static func publish(for process: Process) throws -> Token? {
        guard let directory = configuration.get() else { return nil }
        let pid = process.processIdentifier
        guard pid > 1, process.isRunning else { throw LeaseError.childUnavailable }
        let group = getpgid(pid)
        guard group == pid, group != getpgrp() else { throw LeaseError.childNotIsolated }
        guard let identity = try processIdentity(pid) else { throw LeaseError.childUnavailable }
        guard identity.processGroup == group else { throw LeaseError.childNotIsolated }

        let generation = UUID().uuidString.lowercased()
        let record = Record(generation: generation, processID: pid, processGroup: group,
                            startSeconds: identity.startSeconds, startMicroseconds: identity.startMicroseconds)
        return try withSerializedInterlockAccess {
            guard process.isRunning,
                  let current = try processIdentity(pid),
                  current.processGroup == group,
                  current.startSeconds == identity.startSeconds,
                  current.startMicroseconds == identity.startMicroseconds else {
                throw LeaseError.childUnavailable
            }
            guard let interlock = try Interlock(directory: directory, create: true) else {
                throw LeaseError.interlockUnavailable
            }
            guard try interlock.lockNonblocking() else { throw LeaseError.interlockBusy }
            _ = try scan(interlock)
            try write(record, to: interlock)
            return Token(directory: directory, generation: generation, processGroup: group)
        }
    }

    /// Retires the lease only when its complete process group has drained.
    static func finish(_ token: Token?) {
        withSerializedInterlockAccess {
            guard let token,
                  let interlock = try? Interlock(directory: token.directory, create: false),
                  (try? interlock.lockNonblocking()) == true else { return }
            guard let record = try? read(token.generation, from: interlock),
                  record.processGroup == token.processGroup,
                  (try? isDrained(record)) == true else { return }
            try? remove(token.generation, from: interlock)
        }
    }

    private struct Record: Codable {
        let generation: String
        let processID: Int32
        let processGroup: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private struct ProcessIdentity {
        let processGroup: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private enum LeaseError: Error {
        case childUnavailable
        case childNotIsolated
        case interlockUnavailable
        case interlockBusy
        case malformedRecord
        case processLookupFailed
        case fileOperationFailed
    }

    private static func withSerializedInterlockAccess<T>(_ operation: () throws -> T) rethrows -> T {
        interlockAccessLock.lock()
        defer { interlockAccessLock.unlock() }
        return try operation()
    }

    private final class Configuration: @unchecked Sendable {
        private let lock = NSLock()
        private var directory: URL?

        func get() -> URL? {
            lock.lock(); defer { lock.unlock() }
            return directory
        }

        func set(_ value: URL?) {
            lock.lock(); defer { lock.unlock() }
            directory = value
        }
    }

    private final class Interlock {
        let directory: URL
        let directoryDescriptor: Int32
        private let lockDescriptor: Int32

        init?(directory root: URL, create: Bool) throws {
            let url = root.appendingPathComponent(".background-worker-leases", isDirectory: true)
            if create, mkdir(url.path, mode_t(S_IRWXU)) == -1, errno != EEXIST {
                throw LeaseError.fileOperationFailed
            }
            let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            if descriptor == -1 {
                if !create, errno == ENOENT { return nil }
                throw LeaseError.interlockUnavailable
            }
            var info = stat()
            guard fstat(descriptor, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid(),
                  (info.st_mode & mode_t(S_IRWXG | S_IRWXO)) == 0 else {
                close(descriptor)
                throw LeaseError.interlockUnavailable
            }
            let lock = openat(descriptor, "owner.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
                              mode_t(S_IRUSR | S_IWUSR))
            guard lock >= 0 else {
                close(descriptor)
                throw LeaseError.interlockUnavailable
            }
            self.directory = url
            directoryDescriptor = descriptor
            lockDescriptor = lock
        }

        deinit {
            close(lockDescriptor)
            close(directoryDescriptor)
        }

        func lockNonblocking() throws -> Bool {
            if flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 { return true }
            if errno == EWOULDBLOCK || errno == EAGAIN { return false }
            throw LeaseError.interlockUnavailable
        }
    }

    /// Scans and prunes only records whose exact process group has ended.
    private static func scan(_ interlock: Interlock) throws -> Bool {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: interlock.directory.path) }
        catch { throw LeaseError.fileOperationFailed }
        var records: [(generation: String, record: Record, drained: Bool)] = []
        var busy = false
        for name in names where name.hasSuffix(".lease") {
            let generation = String(name.dropLast(".lease".count))
            // Only a UUID generation can be published by this writer. A
            // damaged generation, however, cannot prove a worker has exited.
            guard UUID(uuidString: generation) != nil else { continue }
            guard let record = try read(generation, from: interlock),
                  record.generation == generation else { throw LeaseError.malformedRecord }
            let drained = try isDrained(record)
            records.append((generation, record, drained))
            if !drained { busy = true }
        }
        // Preserve every on-disk generation while any worker is alive.
        if busy { return true }
        for item in records where item.drained { try remove(item.generation, from: interlock) }
        for name in names where name.hasSuffix(".tmp") {
            let generation = String(name.dropLast(".tmp".count))
            if UUID(uuidString: generation) != nil {
                _ = unlinkat(interlock.directoryDescriptor, name, 0)
            }
        }
        return busy
    }

    private static func processIdentity(_ pid: Int32) throws -> ProcessIdentity? {
        errno = 0
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        let count = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        if count == 0, errno == ESRCH { return nil }
        guard count == size else {
            throw LeaseError.processLookupFailed
        }
        return ProcessIdentity(processGroup: Int32(info.pbi_pgid), startSeconds: info.pbi_start_tvsec,
                               startMicroseconds: info.pbi_start_tvusec)
    }

    private static func isDrained(_ record: Record) throws -> Bool {
        guard record.processID > 1, record.processGroup > 1,
              record.processGroup == record.processID,
              record.startMicroseconds < 1_000_000 else { throw LeaseError.malformedRecord }

        if let leader = try processIdentity(record.processID) {
            let sameLeader = leader.startSeconds == record.startSeconds
                && leader.startMicroseconds == record.startMicroseconds
            if sameLeader, leader.processGroup != record.processGroup { return false }
            // If the PID was reused inside a group with the same number, keep
            // the lease until that group drains; it may still contain our child.
        }

        if killpg(record.processGroup, 0) == 0 { return false }
        switch errno {
        case ESRCH: return true
        case EPERM: return false
        default: throw LeaseError.processLookupFailed
        }
    }

    private static func write(_ record: Record, to interlock: Interlock) throws {
        guard let data = try? JSONEncoder().encode(record), data.count <= recordLimit else {
            throw LeaseError.fileOperationFailed
        }
        let temporary = "\(record.generation).tmp"
        let final = "\(record.generation).lease"
        let descriptor = openat(interlock.directoryDescriptor, temporary,
                                O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
                                mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw LeaseError.fileOperationFailed }
        var succeeded = false
        defer {
            close(descriptor)
            if !succeeded { _ = unlinkat(interlock.directoryDescriptor, temporary, 0) }
        }
        try writeAll(data, to: descriptor)
        guard fsync(descriptor) == 0,
              renameat(interlock.directoryDescriptor, temporary, interlock.directoryDescriptor, final) == 0,
              fsync(interlock.directoryDescriptor) == 0 else { throw LeaseError.fileOperationFailed }
        succeeded = true
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw LeaseError.fileOperationFailed }
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw LeaseError.fileOperationFailed }
                offset += count
            }
        }
    }

    private static func read(_ generation: String, from interlock: Interlock) throws -> Record? {
        let name = "\(generation).lease"
        let descriptor = openat(interlock.directoryDescriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor == -1, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw LeaseError.fileOperationFailed }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_size > 0, info.st_size <= off_t(recordLimit) else {
            throw LeaseError.malformedRecord
        }
        var bytes = [UInt8](repeating: 0, count: recordLimit + 1)
        let count = readAll(from: descriptor, into: &bytes)
        guard count > 0, count <= recordLimit,
              let record = try? JSONDecoder().decode(Record.self, from: Data(bytes.prefix(count))) else {
            throw LeaseError.malformedRecord
        }
        return record
    }

    private static func readAll(from descriptor: Int32, into bytes: inout [UInt8]) -> Int {
        var total = 0
        while total < bytes.count {
            let count = bytes.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress?.advanced(by: total), raw.count - total)
            }
            if count == 0 { return total }
            if count < 0 {
                if errno == EINTR { continue }
                return -1
            }
            total += count
        }
        return total
    }

    private static func remove(_ generation: String, from interlock: Interlock) throws {
        if unlinkat(interlock.directoryDescriptor, "\(generation).lease", 0) == -1, errno != ENOENT {
            throw LeaseError.fileOperationFailed
        }
        guard fsync(interlock.directoryDescriptor) == 0 else { throw LeaseError.fileOperationFailed }
    }
}
