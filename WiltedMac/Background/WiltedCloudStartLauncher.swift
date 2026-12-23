import Darwin
import Foundation
import WiltedProducer

struct WiltedCloudStartLaunch: Sendable {
    let resultPath: URL
    let processID: Int32
}

enum WiltedCloudStartLaunchError: Error, Equatable, Sendable {
    case unavailable
    case unsafePath
    case spawnFailed(Int32)
}

/// What the tracker needs from the detached `cloud-start` launcher.
protocol WiltedCloudStartLaunching: Sendable {
    func newResultPath(requestID: String) throws -> URL
    func launch(request: Data, resultPath: URL, requestID: String) throws -> WiltedCloudStartLaunch
    func readResult(at url: URL) -> Data?
    func isProcessAlive(_ processID: Int32) -> Bool
    func removeResult(at url: URL)
    func resultFiles() -> [URL]
    func cleanupLeftovers(activeRequestIDs: Set<String>, now: Date)
}

/// Runs the worker's `cloud-start` as its own `setsid` process. The request
/// travels through standard input and is never written to disk. Standard
/// output and error go to owner-only files in an owner-only folder under the
/// app state directory; the answer is the file named by `resultPath`.
struct WiltedCloudStartLauncher: WiltedCloudStartLaunching {
    static let folderName = "cloud-start"
    static let leftoverAge: TimeInterval = 24 * 60 * 60
    static let maximumResultBytes = 1_048_576

    let stateDirectory: URL
    let configuration: SubprocessPodcastPipelineRunner.Configuration
    let now: @Sendable () -> Date
    /// How long the whole request may take to reach the child.
    var writeTimeout: TimeInterval = 30

    init(
        stateDirectory: URL,
        configuration: SubprocessPodcastPipelineRunner.Configuration = .resolved(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.stateDirectory = stateDirectory
        self.configuration = configuration
        self.now = now
    }

    var directory: URL { stateDirectory.appendingPathComponent(Self.folderName, isDirectory: true) }

    func newResultPath(requestID: String) throws -> URL {
        try ensureDirectory()
        let safeID = String(requestID.lowercased().filter { $0.isHexDigit || $0 == "-" }.prefix(64))
        let prefix = safeID.isEmpty ? "request" : safeID
        return directory.appendingPathComponent("\(prefix)-\(UUID().uuidString.lowercased()).json")
    }

    func launch(request: Data, resultPath: URL, requestID: String) throws -> WiltedCloudStartLaunch {
        try ensureDirectory()
        guard resultPath.deletingLastPathComponent().standardizedFileURL
            == directory.standardizedFileURL else { throw WiltedCloudStartLaunchError.unsafePath }
        let fileManager = FileManager.default
        guard fileManager.isExecutableFile(atPath: configuration.interpreterURL.path),
              fileManager.fileExists(atPath: configuration.workerURL.path) else {
            throw WiltedCloudStartLaunchError.unavailable
        }

        let stem = resultPath.deletingPathExtension().lastPathComponent
        let outputPath = directory.appendingPathComponent("\(stem).out")
        let errorPath = directory.appendingPathComponent("\(stem).err")
        let outputFD = openOwnerOnly(outputPath)
        let errorFD = openOwnerOnly(errorPath)
        guard outputFD >= 0, errorFD >= 0 else {
            if outputFD >= 0 { _ = Darwin.close(outputFD) }
            if errorFD >= 0 { _ = Darwin.close(errorFD) }
            throw WiltedCloudStartLaunchError.unavailable
        }
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            let code = errno
            _ = Darwin.close(outputFD)
            _ = Darwin.close(errorFD)
            removeOutput(stem: stem)
            throw WiltedCloudStartLaunchError.spawnFailed(code)
        }
        let readFD = pipeFDs[0], writeFD = pipeFDs[1]
        // Another spawn elsewhere in the app must not inherit the write end,
        // or this child would never see the end of its request.
        for descriptor in pipeFDs { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }

        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, readFD, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, outputFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errorFD, STDERR_FILENO)
        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Only the three descriptors duplicated above reach the child.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var environment = ProcessInfo.processInfo.environment
        if let pythonPath = configuration.pythonPath { environment["PYTHONPATH"] = pythonPath.path }
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["WILTED_PIPELINE_TIMEOUT_S"] = String(configuration.timeout)
        environment["PATH"] = configuration.workerPATH(inherited: environment["PATH"])

        let arguments = [configuration.interpreterURL.path, configuration.workerURL.path]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for pointer in argv { if let pointer { free(pointer) } }
            for pointer in envp { if let pointer { free(pointer) } }
        }
        var processID: pid_t = 0
        let status: Int32 = configuration.interpreterURL.path.withCString { executable in
            argv.withUnsafeMutableBufferPointer { argvBuffer in
                envp.withUnsafeMutableBufferPointer { envBuffer in
                    posix_spawn(&processID, executable, &actions, &attributes,
                                argvBuffer.baseAddress, envBuffer.baseAddress)
                }
            }
        }
        if status != 0 {
            for descriptor in [readFD, writeFD, outputFD, errorFD] { _ = Darwin.close(descriptor) }
            removeOutput(stem: stem)
            throw WiltedCloudStartLaunchError.spawnFailed(status)
        }
        _ = Darwin.close(readFD)
        _ = Darwin.close(outputFD)
        _ = Darwin.close(errorFD)
        // Only this pipe: the app keeps its own SIGPIPE handling.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        _ = fcntl(writeFD, F_SETFL, fcntl(writeFD, F_GETFL) | O_NONBLOCK)
        Self.children.started(processID)
        let child = processID, limit = writeTimeout
        Thread.detachNewThread { Self.own(child, request: request, descriptor: writeFD, limit: limit) }
        return WiltedCloudStartLaunch(resultPath: resultPath, processID: processID)
    }

    /// The one owner of a child: writes its request without blocking the
    /// caller, closes the pipe, then collects its exit status.
    private static func own(_ processID: pid_t, request: Data, descriptor: Int32, limit: TimeInterval) {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, limit) * 1_000_000_000)
        request.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(descriptor, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                guard written < 0, errno == EAGAIN || errno == EINTR else { break }
                let current = DispatchTime.now().uptimeNanoseconds
                guard current < deadline else { break }
                var events = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                _ = Darwin.poll(&events, 1, Int32(min((deadline - current) / 1_000_000 + 1, 30_000)))
            }
        }
        _ = Darwin.close(descriptor)
        var status: Int32 = 0
        while waitpid(processID, &status, 0) < 0 && errno == EINTR {}
        children.exited(processID)
    }

    func readResult(at url: URL) -> Data? {
        var info = stat()
        guard url.path.withCString({ Darwin.lstat($0, &info) }) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == getuid(),
              (info.st_mode & mode_t(0o077)) == 0,
              info.st_size > 0, info.st_size <= Int64(Self.maximumResultBytes) else { return nil }
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { return nil }
        defer { _ = Darwin.close(descriptor) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= Self.maximumResultBytes {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(descriptor, base, min(raw.count, Self.maximumResultBytes + 1 - data.count))
            }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data.count <= Self.maximumResultBytes ? data : nil
    }

    /// Only what this app started and has not yet seen exit. It never touches
    /// the process: that is the owning thread's job alone.
    func isProcessAlive(_ processID: Int32) -> Bool {
        Self.children.isRunning(processID)
    }

    /// Blocks until this app's child has been collected, or the limit passes.
    static func waitForExit(_ processID: Int32, timeout: TimeInterval) -> Bool {
        children.wait(for: processID, timeout: timeout)
    }

    private static let children = WiltedCloudStartChildren()

    /// Removes the answer and that launch's output files, one exact path each.
    func removeResult(at url: URL) {
        guard url.deletingLastPathComponent().standardizedFileURL
            == directory.standardizedFileURL else { return }
        removeFile(url)
        removeOutput(stem: url.deletingPathExtension().lastPathComponent)
    }

    func resultFiles() -> [URL] {
        files().filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
    }

    func cleanupLeftovers(activeRequestIDs: Set<String>, now: Date) {
        for url in files() {
            // File names begin with the request ID.
            if activeRequestIDs.contains(String(url.lastPathComponent.prefix(36))) { continue }
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            guard let modified, now.timeIntervalSince(modified) >= Self.leftoverAge else { continue }
            removeFile(url)
        }
    }

    private func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [])) ?? []
    }

    private func removeOutput(stem: String) {
        for suffix in ["out", "err"] { removeFile(directory.appendingPathComponent("\(stem).\(suffix)")) }
    }

    private func removeFile(_ url: URL) {
        _ = url.path.withCString { Darwin.unlink($0) }
    }

    private func ensureDirectory() throws {
        let path = directory.path
        var info = stat()
        if path.withCString({ Darwin.lstat($0, &info) }) == 0 {
            guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR), info.st_uid == getuid() else {
                throw WiltedCloudStartLaunchError.unsafePath
            }
            _ = Darwin.chmod(path, 0o700)
            return
        }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = Darwin.chmod(path, 0o700)
    }

    private func openOwnerOnly(_ url: URL) -> Int32 {
        url.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) }
    }
}

/// The children still running, shared by every launcher value.
private final class WiltedCloudStartChildren: @unchecked Sendable {
    private let condition = NSCondition()
    private var running: Set<pid_t> = []

    func started(_ processID: pid_t) {
        condition.lock()
        defer { condition.unlock() }
        running.insert(processID)
    }

    func exited(_ processID: pid_t) {
        condition.lock()
        defer { condition.unlock() }
        running.remove(processID)
        condition.broadcast()
    }

    func isRunning(_ processID: pid_t) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return running.contains(processID)
    }

    func wait(for processID: pid_t, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while running.contains(processID) {
            if !condition.wait(until: deadline) { return false }
        }
        return true
    }
}
