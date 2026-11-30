import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import WiltedMac

final class WiltedManagedAssetTransferTests: XCTestCase {
    func testAlreadyCancelledTransferReportsCancellationBeforeNetworkOrDiskWork() async {
        let artifact = WiltedManagedAssets.pinnedArtifacts[0]
        let destination = temporaryDestination()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await URLSessionWiltedAssetTransfer().transfer(artifact, from: nil, to: destination) { _ in
                XCTFail("A cancelled download must not publish progress.")
            }
        }
        do {
            _ = try await task.value
            XCTFail("Expected cancellation.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testAlreadyCancelledRemoteDownloadFinishesWithoutResumingSessionTask() async {
        let url = remoteURL()
        let fixture = WiltedAssetURLProtocolFixture(chunks: [Data("unused".utf8)])
        WiltedAssetURLProtocolRegistry.install(fixture, for: url)
        defer { WiltedAssetURLProtocolRegistry.remove(for: url) }

        let destination = temporaryDestination()
        let operation = WiltedManagedAssetRemoteDownload(
            destination: destination,
            expectedBytes: 6,
            progress: { _ in XCTFail("A cancelled download must not publish progress.") },
            configuration: Self.fixtureSessionConfiguration()
        )
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await operation.start(url: url)
        }

        do {
            try await task.value
            XCTFail("Expected cancellation.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(fixture.requestCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    @MainActor
    func testURLSessionDownloadPublishesVerifiedResponse() async throws {
        let body = Data("local model bytes".utf8)
        let url = remoteURL()
        let fixture = WiltedAssetURLProtocolFixture(chunks: [body])
        WiltedAssetURLProtocolRegistry.install(fixture, for: url)
        defer { WiltedAssetURLProtocolRegistry.remove(for: url) }

        let destination = temporaryDestination()
        var lastProgress: Int64?
        let receipt = try await fixtureTransfer().transfer(
            artifact(url: url, byteCount: Int64(body.count)), from: nil, to: destination
        ) { lastProgress = $0 }

        XCTAssertEqual(lastProgress, Int64(body.count))
        XCTAssertEqual(receipt.byteCount, Int64(body.count))
        XCTAssertEqual(receipt.sha256, sha256(body))
        XCTAssertEqual(try Data(contentsOf: destination), body)
        XCTAssertEqual(fixture.requestCount, 1)
        _ = unlink(destination.path)
    }

    func testURLSessionDownloadRejectsNonSuccessStatus() async {
        let url = remoteURL()
        let fixture = WiltedAssetURLProtocolFixture(statusCode: 404, chunks: [Data("missing".utf8)])
        WiltedAssetURLProtocolRegistry.install(fixture, for: url)
        defer { WiltedAssetURLProtocolRegistry.remove(for: url) }
        let destination = temporaryDestination()

        do {
            _ = try await fixtureTransfer().transfer(
                artifact(url: url, byteCount: 7), from: nil, to: destination
            ) { _ in }
            XCTFail("Expected an HTTP error.")
        } catch WiltedManagedAssetError.http {
        } catch {
            XCTFail("Expected an HTTP error, got \(error).")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testURLSessionDownloadRejectsShortBodyAsWrongSize() async {
        let url = remoteURL()
        let fixture = WiltedAssetURLProtocolFixture(chunks: [Data("short".utf8)])
        WiltedAssetURLProtocolRegistry.install(fixture, for: url)
        defer { WiltedAssetURLProtocolRegistry.remove(for: url) }
        let destination = temporaryDestination()

        do {
            _ = try await fixtureTransfer().transfer(
                artifact(url: url, byteCount: 6), from: nil, to: destination
            ) { _ in }
            XCTFail("Expected a size error.")
        } catch WiltedManagedAssetError.size {
        } catch {
            XCTFail("Expected a size error, got \(error).")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testURLSessionDownloadRejectsOversizedBodyAsWrongSize() async {
        let url = remoteURL()
        let fixture = WiltedAssetURLProtocolFixture(chunks: [Data("too large".utf8)])
        WiltedAssetURLProtocolRegistry.install(fixture, for: url)
        defer { WiltedAssetURLProtocolRegistry.remove(for: url) }
        let destination = temporaryDestination()

        do {
            _ = try await fixtureTransfer().transfer(
                artifact(url: url, byteCount: 3), from: nil, to: destination
            ) { _ in }
            XCTFail("Expected a size error.")
        } catch WiltedManagedAssetError.size {
        } catch {
            XCTFail("Expected a size error, got \(error).")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testCancelDuringTransferDoesNotPublishOrReportLateProgress() async {
        let url = remoteURL()
        let fixture = WiltedAssetURLProtocolFixture(
            chunks: [Data(repeating: 0x41, count: 1024 * 1024), Data(repeating: 0x42, count: 1024 * 1024)],
            pauseAfterChunk: 0
        )
        WiltedAssetURLProtocolRegistry.install(fixture, for: url)
        defer {
            fixture.releaseTransfer()
            WiltedAssetURLProtocolRegistry.remove(for: url)
        }

        let destination = temporaryDestination()
        let cancellationStarted = WiltedAssetBoolean()
        let lateProgressCount = WiltedAssetCounter()
        let transfer = fixtureTransfer()
        let artifact = artifact(url: url, byteCount: 2 * 1024 * 1024)
        let task = Task {
            try await transfer.transfer(artifact, from: nil, to: destination) { _ in
                if cancellationStarted.value { lateProgressCount.increment() }
            }
        }

        XCTAssertTrue(fixture.waitForPausedChunk(), "The local URLSession response did not reach its pause point.")
        cancellationStarted.value = true
        task.cancel()
        fixture.releaseTransfer()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(lateProgressCount.value, 0)
    }

    func testURLSessionDownloadRejectsHTTPSDowngradeRedirect() async {
        let url = remoteURL()
        let downgradeURL = URL(string: "http://127.0.0.1/\(UUID().uuidString)")!
        let redirect = WiltedAssetURLProtocolFixture(redirectURL: downgradeURL)
        let target = WiltedAssetURLProtocolFixture(chunks: [Data("must not arrive".utf8)])
        WiltedAssetURLProtocolRegistry.install(redirect, for: url)
        WiltedAssetURLProtocolRegistry.install(target, for: downgradeURL)
        defer {
            WiltedAssetURLProtocolRegistry.remove(for: url)
            WiltedAssetURLProtocolRegistry.remove(for: downgradeURL)
        }
        let destination = temporaryDestination()

        do {
            _ = try await fixtureTransfer().transfer(
                artifact(url: url, byteCount: 15), from: nil, to: destination
            ) { _ in }
            XCTFail("Expected an HTTP error for a downgrade redirect.")
        } catch WiltedManagedAssetError.http {
        } catch {
            XCTFail("Expected an HTTP error, got \(error).")
        }
        XCTAssertEqual(redirect.requestCount, 1)
        XCTAssertEqual(target.requestCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    private func fixtureTransfer() -> URLSessionWiltedAssetTransfer {
        URLSessionWiltedAssetTransfer(sessionConfiguration: Self.fixtureSessionConfiguration)
    }

    private static func fixtureSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WiltedAssetURLProtocol.self]
        return configuration
    }

    private func artifact(url: URL, byteCount: Int64) -> WiltedManagedAssetArtifact {
        WiltedManagedAssetArtifact(filename: "fixture.bin", byteCount: byteCount, sha256: "unused", remoteURL: url)
    }

    private func remoteURL() -> URL {
        URL(string: "https://huggingface.co/wilted-test/\(UUID().uuidString)")!
    }

    private func temporaryDestination() -> URL {
        var canonicalPath = [CChar](repeating: 0, count: Int(PATH_MAX))
        let temporaryDirectory = FileManager.default.temporaryDirectory
        guard Darwin.realpath(temporaryDirectory.path, &canonicalPath) != nil else {
            fatalError("Could not canonicalize fixture temporary directory")
        }
        return URL(filePath: String(cString: canonicalPath), directoryHint: .isDirectory)
            .appending(path: UUID().uuidString)
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private final class WiltedAssetURLProtocol: URLProtocol, @unchecked Sendable {
    private var fixture: WiltedAssetURLProtocolFixture?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "http" || request.url?.scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let fixture = WiltedAssetURLProtocolRegistry.fixture(for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        self.fixture = fixture
        fixture.recordRequest()

        if let redirectURL = fixture.redirectURL {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": redirectURL.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectURL), redirectResponse: response)
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: fixture.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Length": String(fixture.totalByteCount),
                "Content-Type": "application/octet-stream"
            ]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for (index, chunk) in fixture.chunks.enumerated() {
            guard !fixture.isStopped else { return }
            client?.urlProtocol(self, didLoad: chunk)
            if index == fixture.pauseAfterChunk {
                fixture.signalPausedChunk()
                fixture.waitForRelease()
            }
        }
        guard !fixture.isStopped else { return }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        fixture?.stop()
    }
}

private final class WiltedAssetURLProtocolFixture: @unchecked Sendable {
    let statusCode: Int
    let chunks: [Data]
    let redirectURL: URL?
    let pauseAfterChunk: Int?
    let totalByteCount: Int

    private let lock = NSLock()
    private let pausedChunk = DispatchSemaphore(value: 0)
    private let releaseGate = DispatchSemaphore(value: 0)
    private var stopped = false
    private var requests = 0

    init(
        statusCode: Int = 200,
        chunks: [Data] = [],
        redirectURL: URL? = nil,
        pauseAfterChunk: Int? = nil
    ) {
        self.statusCode = statusCode
        self.chunks = chunks
        self.redirectURL = redirectURL
        self.pauseAfterChunk = pauseAfterChunk
        totalByteCount = chunks.reduce(0) { $0 + $1.count }
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func recordRequest() {
        lock.lock()
        requests += 1
        lock.unlock()
    }

    func signalPausedChunk() { pausedChunk.signal() }

    func waitForPausedChunk() -> Bool {
        pausedChunk.wait(timeout: .now() + 5) == .success
    }

    func waitForRelease() {
        _ = releaseGate.wait(timeout: .now() + 10)
    }

    func releaseTransfer() { releaseGate.signal() }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        releaseTransfer()
    }
}

private enum WiltedAssetURLProtocolRegistry {
    private static let storage = WiltedAssetURLProtocolStorage()

    static func install(_ fixture: WiltedAssetURLProtocolFixture, for url: URL) {
        storage.set(fixture, for: url)
    }

    static func remove(for url: URL) {
        storage.remove(for: url)
    }

    static func fixture(for url: URL) -> WiltedAssetURLProtocolFixture? {
        storage.fixture(for: url)
    }
}

private final class WiltedAssetURLProtocolStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var fixtures: [String: WiltedAssetURLProtocolFixture] = [:]

    func set(_ fixture: WiltedAssetURLProtocolFixture, for url: URL) {
        lock.lock()
        fixtures[url.absoluteString] = fixture
        lock.unlock()
    }

    func remove(for url: URL) {
        lock.lock()
        fixtures[url.absoluteString] = nil
        lock.unlock()
    }

    func fixture(for url: URL) -> WiltedAssetURLProtocolFixture? {
        lock.lock()
        defer { lock.unlock() }
        return fixtures[url.absoluteString]
    }
}

private final class WiltedAssetBoolean: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = false

    var value: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
        set {
            lock.lock()
            storedValue = newValue
            lock.unlock()
        }
    }
}

private final class WiltedAssetCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedValue
    }

    func increment() {
        lock.lock()
        storedValue += 1
        lock.unlock()
    }
}
