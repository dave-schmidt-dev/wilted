import Darwin
import Foundation
import XCTest
@testable import WiltedMac

final class WiltedMacControlServerTests: XCTestCase {
    func testStartCreatesFolder0700AndSocket0600AndStopRemovesSocket() throws {
        let base = try shortSocketBaseDirectory()
        let controlDir = base.appendingPathComponent("ctl", isDirectory: true)
        let server = WiltedMacControlServer(controlDirectory: controlDir) { _ in
            .ok("0 feeds.", feeds: [])
        }
        addTeardownBlock { server.stop() }
        try server.start()

        var dirStat = stat()
        XCTAssertEqual(Darwin.lstat(controlDir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)

        var sockStat = stat()
        XCTAssertEqual(Darwin.lstat(server.socketURL.path, &sockStat), 0)
        XCTAssertEqual(sockStat.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(sockStat.st_mode & 0o777, 0o600)

        let reply = try sendRaw("{\"v\":1,\"command\":\"list\"}\n", to: server.socketURL.path)
        let response = try JSONDecoder().decode(WiltedMacControlResponse.self, from: Data(reply.utf8))
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.v, 1)
        XCTAssertEqual(response.feeds, [])

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.socketURL.path))
    }

    func testGroupReadableFolderIsRefused() throws {
        let base = try shortSocketBaseDirectory()
        let controlDir = base.appendingPathComponent("grp", isDirectory: true)
        XCTAssertEqual(Darwin.mkdir(controlDir.path, 0o750), 0)
        XCTAssertEqual(Darwin.chmod(controlDir.path, 0o750), 0)

        let server = WiltedMacControlServer(controlDirectory: controlDir) { _ in .ok("ok") }
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? WiltedMacControlServerError, .insecureDirectory)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.socketURL.path))
    }

    func testSymlinkedFolderIsRefused() throws {
        let base = try shortSocketBaseDirectory()
        let realDir = base.appendingPathComponent("real", isDirectory: true)
        let linkDir = base.appendingPathComponent("link", isDirectory: true)
        XCTAssertEqual(Darwin.mkdir(realDir.path, 0o700), 0)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let server = WiltedMacControlServer(controlDirectory: linkDir) { _ in .ok("ok") }
        XCTAssertThrowsError(try server.start()) { error in
            XCTAssertEqual(error as? WiltedMacControlServerError, .insecureDirectory)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: realDir.appendingPathComponent("ctl.sock").path))
    }

    func testStaleSocketIsReplaced() throws {
        let base = try shortSocketBaseDirectory()
        let controlDir = base.appendingPathComponent("stl", isDirectory: true)
        XCTAssertEqual(Darwin.mkdir(controlDir.path, 0o700), 0)
        let stalePath = controlDir.appendingPathComponent("ctl.sock").path
        try createStaleSocket(at: stalePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stalePath))

        let server = WiltedMacControlServer(controlDirectory: controlDir) { _ in .ok("replaced") }
        addTeardownBlock { server.stop() }
        try server.start()

        let reply = try sendRaw("{\"v\":1,\"command\":\"refresh\"}\n", to: server.socketURL.path)
        let response = try JSONDecoder().decode(WiltedMacControlResponse.self, from: Data(reply.utf8))
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.message, "replaced")
    }

    func testLiveSocketIsLeftAlone() throws {
        let base = try shortSocketBaseDirectory()
        let controlDir = base.appendingPathComponent("liv", isDirectory: true)
        let first = WiltedMacControlServer(controlDirectory: controlDir) { _ in .ok("first") }
        addTeardownBlock { first.stop() }
        try first.start()

        let second = WiltedMacControlServer(controlDirectory: controlDir) { _ in .ok("second") }
        XCTAssertThrowsError(try second.start()) { error in
            XCTAssertEqual(error as? WiltedMacControlServerError, .liveSocketExists)
        }
        second.stop()

        let reply = try sendRaw("{\"v\":1,\"command\":\"list\"}\n", to: first.socketURL.path)
        let response = try JSONDecoder().decode(WiltedMacControlResponse.self, from: Data(reply.utf8))
        XCTAssertEqual(response.message, "first")
    }

    func testPeerWithDifferentUIDIsRejected() throws {
        let base = try shortSocketBaseDirectory()
        let controlDir = base.appendingPathComponent("uid", isDirectory: true)
        let invoked = LockedFlag()
        let server = WiltedMacControlServer(
            controlDirectory: controlDir,
            peerAuthenticator: { _ in false }
        ) { _ in
            invoked.set()
            return .ok("should not run")
        }
        addTeardownBlock { server.stop() }
        try server.start()

        let reply = try sendRaw("{\"v\":1,\"command\":\"list\"}\n", to: server.socketURL.path)
        XCTAssertTrue(reply.isEmpty, "rejected peer must receive no response")
        XCTAssertFalse(invoked.value)
    }

    func testDefaultPeerCheckComparesTheRealPeerUser() throws {
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { pair.forEach { _ = Darwin.close($0) } }
        XCTAssertTrue(WiltedMacControlServer.defaultPeerAuthenticator(fd: pair[0]))
        XCTAssertFalse(WiltedMacControlServer.defaultPeerAuthenticator(fd: pair[0], expectedUID: geteuid() + 1))
        XCTAssertFalse(WiltedMacControlServer.defaultPeerAuthenticator(fd: -1), "an unreadable peer is refused")
    }

    func testOversizedMalformedWrongVersionAndUnknownFieldReturnBadRequest() throws {
        let base = try shortSocketBaseDirectory()
        let controlDir = base.appendingPathComponent("bad", isDirectory: true)
        let server = WiltedMacControlServer(controlDirectory: controlDir) { _ in .ok("ok") }
        addTeardownBlock { server.stop() }
        try server.start()

        let hugePayload = "{\"v\":1,\"command\":\"rename\",\"feed\":\"a\",\"name\":\""
            + String(repeating: "x", count: 70_000) + "\"}\n"
        let cases: [(String, String)] = [
            ("oversized", hugePayload),
            ("malformed", "{not-json\n"),
            ("wrong-version", "{\"v\":2,\"command\":\"list\"}\n"),
            ("unknown-command", "{\"v\":1,\"command\":\"bogus\"}\n"),
            ("unknown-field", "{\"v\":1,\"command\":\"list\",\"extra\":true}\n"),
            ("http-url", "{\"v\":1,\"command\":\"follow\",\"url\":\"http://example.test/feed.xml\"}\n"),
            ("missing-newline", "{\"v\":1,\"command\":\"list\"}"),
        ]

        for (label, payload) in cases {
            let reply = try sendRaw(payload, to: server.socketURL.path, closeWriteHalf: label == "missing-newline")
            let response = try JSONDecoder().decode(WiltedMacControlResponse.self, from: Data(reply.utf8))
            XCTAssertFalse(response.ok, "\(label) must fail")
            XCTAssertEqual(response.code, .badRequest, "\(label) must return bad-request")
        }
    }

    func testSlowRequestTimesOutWithBadRequestOrClose() throws {
        let base = try shortSocketBaseDirectory()
        let controlDir = base.appendingPathComponent("slw", isDirectory: true)
        let server = WiltedMacControlServer(controlDirectory: controlDir, readTimeout: 0.15) { _ in .ok("ok") }
        addTeardownBlock { server.stop() }
        try server.start()

        let fd = try connectSocket(path: server.socketURL.path)
        defer { Darwin.close(fd) }
        let partial = Data("{\"v\":1".utf8)
        partial.withUnsafeBytes { raw in
            _ = Darwin.write(fd, raw.baseAddress!, raw.count)
        }

        let reply = readAll(from: fd, timeoutSeconds: 2.0)
        if !reply.isEmpty {
            let response = try JSONDecoder().decode(WiltedMacControlResponse.self, from: Data(reply.utf8))
            XCTAssertFalse(response.ok)
            XCTAssertEqual(response.code, .badRequest)
        }
    }

    // MARK: - Helpers

    private func shortSocketBaseDirectory() throws -> URL {
        let shortID = String(UUID().uuidString.prefix(8))
        if let envParent = ProcessInfo.processInfo.environment["WILTED_TEST_TMPDIR"], !envParent.isEmpty {
            let candidate = URL(fileURLWithPath: envParent, isDirectory: true)
                .appendingPathComponent("wc-\(shortID)", isDirectory: true)
            let probePath = candidate.appendingPathComponent("ctl/ctl.sock").path
            if probePath.utf8.count <= WiltedMacControlServer.maxSocketPathUTF8Bytes {
                try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
                addTeardownBlock { try? FileManager.default.removeItem(at: candidate) }
                return candidate
            }
        }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        let parent: URL
        if length > 1 {
            let bytes = buffer.prefix(length - 1).map { UInt8(bitPattern: $0) }
            parent = URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self), isDirectory: true)
        } else {
            parent = FileManager.default.temporaryDirectory
        }
        let directory = parent.appendingPathComponent("wc-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func createStaleSocket(at path: String) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        let offset = MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)!
        let length = offset + bytes.count + 1
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: bytes)
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(length))
            }
        }
        XCTAssertEqual(result, 0)
    }

    private func connectSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        let offset = MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path)!
        let length = offset + bytes.count + 1
        address.sun_len = UInt8(length)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: bytes)
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(length))
            }
        }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .ECONNREFUSED)
        }
        return fd
    }

    private func sendRaw(
        _ text: String,
        to path: String,
        closeWriteHalf: Bool = false
    ) throws -> String {
        let fd = try connectSocket(path: path)
        defer { Darwin.close(fd) }
        let payload = Data(text.utf8)
        var written = 0
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while written < raw.count {
                let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if count > 0 { written += count }
                else if count < 0 && errno == EINTR { continue }
                else { break }
            }
        }
        if closeWriteHalf {
            Darwin.shutdown(fd, SHUT_WR)
        }
        return readAll(from: fd, timeoutSeconds: 5.0)
    }

    private func readAll(from fd: Int32, timeoutSeconds: TimeInterval) -> String {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, Int32(max(1, Int(remaining * 1000))))
            if ready <= 0 { break }
            let count = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!, raw.count)
            }
            if count > 0 { data.append(chunk, count: count) }
            else { break }
        }
        return String(decoding: data, as: UTF8.self)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func set() { lock.lock(); flag = true; lock.unlock() }
}
