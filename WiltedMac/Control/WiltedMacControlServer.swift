import AppKit
import Darwin
import Foundation
import os

enum WiltedMacControlServerError: Error, Equatable {
    case pathTooLong
    case directoryCreateFailed(Int32)
    case insecureDirectory
    case notASocket
    case liveSocketExists
    case insecureSocket
    case socketFailed(Int32)
}

/// Local Unix stream socket server for feed control commands.
/// All socket I/O runs on private background queues; accepted commands dispatch to `handler`.
final class WiltedMacControlServer: @unchecked Sendable {
    typealias RequestHandler = @Sendable (WiltedMacControlRequest) async -> WiltedMacControlResponse
    typealias PeerAuthenticator = @Sendable (Int32) -> Bool

    static let socketFilename = "ctl.sock"
    static let maxSocketPathUTF8Bytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    private static let log = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Control")

    let controlDirectory: URL
    let socketURL: URL

    private let handler: RequestHandler
    private let readTimeout: TimeInterval
    private let writeTimeout: TimeInterval
    private let maxRequestBytes: Int
    private let expectedUID: uid_t
    private let peerAuthenticator: PeerAuthenticator

    private let acceptQueue = DispatchQueue(label: "com.zerodelta.wilted.mac.control.accept", qos: .utility)
    private let ioQueue = DispatchQueue(
        label: "com.zerodelta.wilted.mac.control.io",
        qos: .utility,
        attributes: .concurrent
    )
    private let stateLock = NSLock()
    private var acceptSource: DispatchSourceRead?
    private var stopSemaphore: DispatchSemaphore?
    private var listenFD: Int32 = -1
    private var running = false

    @MainActor private(set) static var launch: WiltedMacControlServer?
    @MainActor private static var terminationObserver: NSObjectProtocol?

    init(
        controlDirectory: URL,
        readTimeout: TimeInterval = WiltedMacControlProtocol.readTimeout,
        writeTimeout: TimeInterval = WiltedMacControlProtocol.writeTimeout,
        maxRequestBytes: Int = WiltedMacControlProtocol.maxRequestBytes,
        expectedUID: uid_t = geteuid(),
        peerAuthenticator: PeerAuthenticator? = nil,
        handler: @escaping RequestHandler
    ) {
        self.controlDirectory = controlDirectory
        self.socketURL = controlDirectory.appendingPathComponent(Self.socketFilename)
        self.readTimeout = readTimeout
        self.writeTimeout = writeTimeout
        self.maxRequestBytes = maxRequestBytes
        self.expectedUID = expectedUID
        self.peerAuthenticator = peerAuthenticator ?? { fd in
            Self.defaultPeerAuthenticator(fd: fd, expectedUID: expectedUID)
        }
        self.handler = handler
    }

    deinit {
        stop()
    }

    static func defaultPeerAuthenticator(fd: Int32, expectedUID: uid_t = geteuid()) -> Bool {
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard Darwin.getpeereid(fd, &peerUID, &peerGID) == 0 else { return false }
        return peerUID == expectedUID
    }

    /// Starts the launch-owned control server in the library folder. The caller excludes tests and fixtures.
    @MainActor
    static func startForLaunch(model: WiltedMacModel, stateDirectory: URL) {
        guard launch == nil else { return }
        let commands = WiltedMacControlCommands(model: model)
        let directory = stateDirectory.appendingPathComponent("control", isDirectory: true)
        let server = WiltedMacControlServer(controlDirectory: directory) { request in
            await commands.execute(request)
        }
        do {
            try server.start()
            launch = server
            if terminationObserver == nil {
                terminationObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.willTerminateNotification,
                    object: nil,
                    queue: .main
                ) { _ in
                    // Synchronous on purpose: the process may exit before a queued task runs.
                    MainActor.assumeIsolated { Self.stopForLaunch() }
                }
            }
            Self.log.info("control server started")
        } catch {
            Self.log.warning("control server not started: \(String(describing: error), privacy: .public)")
        }
    }

    @MainActor
    static func stopForLaunch() {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
            terminationObserver = nil
        }
        guard let server = launch else { return }
        launch = nil
        server.stop()
        Self.log.info("control server stopped")
    }

    func start() throws {
        stateLock.lock()
        guard !running else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        let socketPath = socketURL.path
        let pathBytes = try Self.validateSocketPath(socketPath)
        try prepareControlDirectory()
        try checkAndCleanExistingSocket(at: socketPath, pathBytes: pathBytes)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw WiltedMacControlServerError.socketFailed(errno) }

        do {
            try Self.configureSocket(fd)
            try Self.bind(fd: fd, pathBytes: pathBytes)
        } catch {
            Darwin.close(fd)
            throw error
        }

        // Socket exists on disk now; clean it up if chmod, verify, or listen fails.
        do {
            guard Darwin.chmod(socketPath, 0o600) == 0 else {
                throw WiltedMacControlServerError.socketFailed(errno)
            }
            var st = stat()
            guard Darwin.lstat(socketPath, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFSOCK,
                  (st.st_mode & 0o777) == 0o600 else {
                throw WiltedMacControlServerError.insecureSocket
            }
            guard Darwin.listen(fd, 16) == 0 else {
                throw WiltedMacControlServerError.socketFailed(errno)
            }
        } catch {
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw error
        }

        let semaphore = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            semaphore.signal()
        }

        stateLock.lock()
        listenFD = fd
        running = true
        acceptSource = source
        stopSemaphore = semaphore
        stateLock.unlock()

        source.resume()
    }

    func stop() {
        stateLock.lock()
        guard running else {
            stateLock.unlock()
            return
        }
        running = false
        let source = acceptSource
        let semaphore = stopSemaphore
        acceptSource = nil
        stopSemaphore = nil
        listenFD = -1
        stateLock.unlock()

        source?.cancel()
        _ = semaphore?.wait(timeout: .now() + 2)
    }

    // MARK: - Directory and socket setup

    private func prepareControlDirectory() throws {
        let dirPath = controlDirectory.path
        let parent = controlDirectory.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        if Darwin.mkdir(dirPath, 0o700) != 0 && errno != EEXIST {
            throw WiltedMacControlServerError.directoryCreateFailed(errno)
        }
        // O_NOFOLLOW rejects symlinks atomically; O_DIRECTORY rejects non-directories.
        let dirFD = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else {
            throw WiltedMacControlServerError.insecureDirectory
        }
        defer { Darwin.close(dirFD) }

        var st = stat()
        guard Darwin.fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == expectedUID,
              (st.st_mode & 0o077) == 0,
              (st.st_mode & 0o700) == 0o700 else {
            throw WiltedMacControlServerError.insecureDirectory
        }
    }

    private func checkAndCleanExistingSocket(at socketPath: String, pathBytes: [UInt8]) throws {
        var st = stat()
        if Darwin.lstat(socketPath, &st) != 0 {
            if errno == ENOENT { return }
            throw WiltedMacControlServerError.socketFailed(errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            throw WiltedMacControlServerError.notASocket
        }

        let probeFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else { throw WiltedMacControlServerError.socketFailed(errno) }
        defer { Darwin.close(probeFD) }
        try Self.configureSocket(probeFD)

        var address = Self.makeAddress(pathBytes: pathBytes)
        let addressLength = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)! + pathBytes.count + 1)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(probeFD, $0, addressLength)
            }
        }
        if result == 0 {
            throw WiltedMacControlServerError.liveSocketExists
        }
        let code = errno
        if code == ECONNREFUSED {
            guard Darwin.unlink(socketPath) == 0 || errno == ENOENT else {
                throw WiltedMacControlServerError.socketFailed(errno)
            }
            return
        }
        if code == ENOENT { return }
        throw WiltedMacControlServerError.liveSocketExists
    }

    // MARK: - Accept and per-connection I/O

    private func acceptPendingConnections() {
        stateLock.lock()
        let fd = listenFD
        let isRunning = running
        stateLock.unlock()
        guard isRunning, fd >= 0 else { return }

        while true {
            let clientFD = Darwin.accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                return
            }
            ioQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.handleConnection(clientFD)
            }
        }
    }

    private func handleConnection(_ clientFD: Int32) {
        do {
            try Self.configureSocket(clientFD)
        } catch {
            Darwin.close(clientFD)
            return
        }

        guard peerAuthenticator(clientFD) else {
            Self.log.warning("control peer rejected")
            Darwin.close(clientFD)
            return
        }

        let readOutcome = readRequestLine(from: clientFD)
        switch readOutcome {
        case .emptyEOF:
            Darwin.close(clientFD)
            return
        case let .rejected(message, shortWrite):
            Self.log.info("control command=invalid code=bad-request")
            Self.writeAndClose(
                .error(.badRequest, message),
                to: clientFD,
                timeout: shortWrite ? min(0.5, writeTimeout) : writeTimeout
            )
            return
        case let .line(lineData):
            let request: WiltedMacControlRequest
            do {
                request = try WiltedMacControlProtocol.decodeRequest(lineData)
            } catch let error as WiltedMacControlDecodeError {
                Self.log.info("control command=invalid code=bad-request")
                Self.writeAndClose(.error(.badRequest, error.message), to: clientFD, timeout: writeTimeout)
                return
            } catch {
                Self.log.info("control command=invalid code=bad-request")
                Self.writeAndClose(.error(.badRequest, "Malformed request."), to: clientFD, timeout: writeTimeout)
                return
            }

            // Unstructured task so a peer disconnect cannot cancel a started command.
            let handler = self.handler
            let ioQueue = self.ioQueue
            let writeTimeout = self.writeTimeout
            Task {
                let response = await handler(request)
                ioQueue.async {
                    Self.writeAndClose(response, to: clientFD, timeout: writeTimeout)
                }
            }
        }
    }

    private enum ReadOutcome {
        case emptyEOF
        case rejected(String, shortWrite: Bool)
        case line(Data)
    }

    private func readRequestLine(from fd: Int32) -> ReadOutcome {
        let deadline = Date().addingTimeInterval(readTimeout)
        var buffer = Data()
        buffer.reserveCapacity(1024)
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                return .rejected("Request timed out.", shortWrite: true)
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeoutMs = Int32(min(max(1, Int(ceil(remaining * 1000))), Int(Int32.max)))
            let ready = Darwin.poll(&pfd, 1, timeoutMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return .emptyEOF
            }
            if ready == 0 {
                return .rejected("Request timed out.", shortWrite: true)
            }

            let count = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                return .emptyEOF
            }
            if count == 0 {
                return buffer.isEmpty
                    ? .emptyEOF
                    : .rejected("Request must end with a newline.", shortWrite: false)
            }

            let limit = maxRequestBytes
            buffer.append(chunk, count: count)
            if let newlineIndex = buffer.firstIndex(of: 0x0A) {
                if newlineIndex + 1 > limit {
                    return .rejected("Request exceeds 64 KiB limit.", shortWrite: false)
                }
                if newlineIndex + 1 < buffer.count {
                    return .rejected("Only one request per connection is allowed.", shortWrite: false)
                }
                var line = buffer.prefix(newlineIndex)
                if line.last == 0x0D { line = line.dropLast() }
                return .line(Data(line))
            }
            if buffer.count >= limit {
                return .rejected("Request exceeds 64 KiB limit.", shortWrite: false)
            }
        }
    }

    private static func writeAndClose(
        _ response: WiltedMacControlResponse,
        to fd: Int32,
        timeout: TimeInterval
    ) {
        defer { Darwin.close(fd) }
        let payload = WiltedMacControlProtocol.encodeResponseLine(response)
        let deadline = Date().addingTimeInterval(timeout)
        var written = 0
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while written < raw.count {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { return }
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let timeoutMs = Int32(min(max(1, Int(ceil(remaining * 1000))), Int(Int32.max)))
                let ready = Darwin.poll(&pfd, 1, timeoutMs)
                if ready < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if ready == 0 { return }
                let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if count > 0 {
                    written += count
                } else if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    continue
                } else {
                    return
                }
            }
        }
    }

    // MARK: - POSIX helpers

    private static func validateSocketPath(_ path: String) throws -> [UInt8] {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, !bytes.contains(0), bytes.count <= maxSocketPathUTF8Bytes else {
            throw WiltedMacControlServerError.pathTooLong
        }
        return bytes
    }

    private static func makeAddress(pathBytes: [UInt8]) -> sockaddr_un {
        var address = sockaddr_un()
        let offset = MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)!
        address.sun_len = UInt8(offset + pathBytes.count + 1)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: pathBytes)
        }
        return address
    }

    private static func configureSocket(_ fd: Int32) throws {
        var noSigPipe: Int32 = 1
        guard Darwin.setsockopt(
            fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)
        ) == 0 else {
            throw WiltedMacControlServerError.socketFailed(errno)
        }
        // A helper process that inherited the listener would keep the socket answering after Wilted quits.
        guard Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            throw WiltedMacControlServerError.socketFailed(errno)
        }
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw WiltedMacControlServerError.socketFailed(errno)
        }
    }

    private static func bind(fd: Int32, pathBytes: [UInt8]) throws {
        var address = makeAddress(pathBytes: pathBytes)
        let length = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)! + pathBytes.count + 1)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length)
            }
        }
        guard result == 0 else {
            throw WiltedMacControlServerError.socketFailed(errno)
        }
    }
}
