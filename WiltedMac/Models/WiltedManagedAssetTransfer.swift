import CryptoKit
import Darwin
import Foundation

struct WiltedManagedAssetArtifact: Equatable, Sendable {
    let filename: String
    let byteCount: Int64
    let sha256: String
    let remoteURL: URL
}

struct WiltedManagedAssetTransferReceipt: Sendable {
    let byteCount: Int64
    let sha256: String
}

protocol WiltedManagedAssetTransferring: Sendable {
    func transfer(
        _ artifact: WiltedManagedAssetArtifact,
        from source: URL?,
        to destination: URL,
        progress: @escaping @MainActor @Sendable (Int64) -> Void
    ) async throws -> WiltedManagedAssetTransferReceipt
}

struct URLSessionWiltedAssetTransfer: WiltedManagedAssetTransferring {
    func transfer(
        _ artifact: WiltedManagedAssetArtifact,
        from source: URL?,
        to destination: URL,
        progress: @escaping @MainActor @Sendable (Int64) -> Void
    ) async throws -> WiltedManagedAssetTransferReceipt {
        try Task.checkCancellation()
        if let source {
            return try await Self.copyVerifiedInput(source, to: destination, expectedBytes: artifact.byteCount, progress: progress)
        }
        guard artifact.remoteURL.scheme == "https", artifact.remoteURL.host == "huggingface.co" else {
            throw WiltedManagedAssetError.http
        }
        let operation = WiltedManagedAssetRemoteDownload(
            destination: destination,
            expectedBytes: artifact.byteCount,
            progress: progress
        )
        try await operation.start(url: artifact.remoteURL)
        return try await Self.hashFile(at: destination, expectedBytes: artifact.byteCount)
    }

    private static func copyVerifiedInput(
        _ source: URL,
        to destination: URL,
        expectedBytes: Int64,
        progress: @escaping @MainActor @Sendable (Int64) -> Void
    ) async throws -> WiltedManagedAssetTransferReceipt {
        let inputFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW)
        guard inputFD >= 0 else { throw WiltedManagedAssetError.fileCreation }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        let outputFD = Darwin.open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode_t(0o600))
        guard outputFD >= 0 else { throw WiltedManagedAssetError.fileCreation }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        var digest = SHA256()
        var received: Int64 = 0
        var succeeded = false
        defer {
            if !succeeded { _ = Darwin.unlink(destination.path) }
        }

        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            received += Int64(data.count)
            guard received <= expectedBytes else { throw WiltedManagedAssetError.size }
            try output.write(contentsOf: data)
            digest.update(data: data)
            await progress(received)
        }
        try output.synchronize()
        guard received == expectedBytes else { throw WiltedManagedAssetError.size }
        succeeded = true
        return WiltedManagedAssetTransferReceipt(
            byteCount: received,
            sha256: digest.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }

    private static func hashFile(
        at url: URL,
        expectedBytes: Int64
    ) async throws -> WiltedManagedAssetTransferReceipt {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw WiltedManagedAssetError.fileCreation }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var digest = SHA256()
        var received: Int64 = 0
        while let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            received += Int64(data.count)
            guard received <= expectedBytes else { throw WiltedManagedAssetError.size }
            digest.update(data: data)
        }
        guard received == expectedBytes else { throw WiltedManagedAssetError.size }
        return WiltedManagedAssetTransferReceipt(
            byteCount: received,
            sha256: digest.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }
}

private final class WiltedManagedAssetRemoteDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let expectedBytes: Int64
    private let progress: @MainActor @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var resultError: Error?
    private var movedFile = false
    private var cancelled = false
    private var lastReportedBytes: Int64 = 0

    init(
        destination: URL,
        expectedBytes: Int64,
        progress: @escaping @MainActor @Sendable (Int64) -> Void
    ) {
        self.destination = destination
        self.expectedBytes = expectedBytes
        self.progress = progress
    }

    func start(url: URL) async throws {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpCookieStorage = nil
                configuration.httpCookieAcceptPolicy = .never
                configuration.urlCredentialStorage = nil
                configuration.urlCache = nil
                configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
                let queue = OperationQueue()
                queue.name = "com.zerodelta.wilted.asset-download"
                queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
                let task = session.downloadTask(with: request)
                lock.lock()
                self.continuation = continuation
                self.session = session
                self.task = task
                let wasCancelled = cancelled
                lock.unlock()
                if wasCancelled { task.cancel() } else { task.resume() }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesWritten <= expectedBytes else {
            setError(WiltedManagedAssetError.size)
            downloadTask.cancel()
            return
        }
        lock.lock()
        let shouldReport = totalBytesWritten - lastReportedBytes >= 1024 * 1024
            || totalBytesWritten == expectedBytes
        if shouldReport { lastReportedBytes = totalBytesWritten }
        lock.unlock()
        if shouldReport {
            Task { @MainActor in self.progress(totalBytesWritten) }
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let response = downloadTask.response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode),
              downloadTask.countOfBytesReceived == expectedBytes,
              WiltedManagedAssets.lstatType(location) == S_IFREG,
              WiltedManagedAssets.pathHasNoSymlinkComponents(destination.deletingLastPathComponent()) else {
            setError(WiltedManagedAssetError.http)
            return
        }
        if Darwin.renamex_np(location.path, destination.path, UInt32(RENAME_EXCL)) != 0 {
            // URLSession may put its temporary file on a different volume.
            guard errno == EXDEV,
                  copyfile(location.path, destination.path, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_EXCL | COPYFILE_NOFOLLOW)) == 0 else {
                setError(WiltedManagedAssetError.filePublication)
                return
            }
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        lock.lock()
        movedFile = true
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let resultError = self.resultError ?? (cancelled ? CancellationError() : error)
        let movedFile = self.movedFile
        lock.unlock()
        if let resultError {
            if movedFile { _ = Darwin.unlink(destination.path) }
            finish(.failure(resultError))
        } else if movedFile {
            Task { @MainActor in self.progress(expectedBytes) }
            finish(.success(()))
        } else {
            finish(.failure(WiltedManagedAssetError.http))
        }
    }

    private func setError(_ error: Error) {
        lock.lock()
        if resultError == nil { resultError = error }
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        let session = self.session
        self.session = nil
        self.task = nil
        lock.unlock()
        session?.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }
}

struct WiltedManagedAssetManifest: Codable {
    struct File: Codable {
        let name: String
        let byteCount: Int64
        let sha256: String
    }

    let schemaVersion: Int
    let bundleIdentifier: String
    let assetID: String
    let revision: String
    let files: [File]
    let installedAt: Date?
}

struct WiltedManagedAssetPaths: Sendable {
    let home: URL
    let applicationSupport: URL
    let resources: URL
    let toolDirectories: [URL]
    let huggingFaceHub: URL
    let speechGPUCohortLock: URL
    let pythonOverride: URL?
    let workerOverride: URL?
    let pythonPathOverride: URL?
    let localModelsDirectoryOverride: URL?
}

enum WiltedManagedAssetError: Error {
    case unsafePath
    case fileCreation
    case filePublication
    case installationVerification
    case http
    case size
    case integrity(String)
}

final class WiltedManagedAssetLock {
    enum Error: Swift.Error { case inUse, unavailable }
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    static func acquire(_ url: URL, createIfMissing: Bool = true) throws -> WiltedManagedAssetLock {
        if !FileManager.default.fileExists(atPath: url.path) {
            guard createIfMissing else { throw Error.unavailable }
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let flags = (createIfMissing ? O_CREAT : 0) | O_RDWR | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK
        let fd = Darwin.open(url.path, flags, mode_t(0o600))
        guard fd >= 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw Error.inUse }
            throw Error.unavailable
        }
        return WiltedManagedAssetLock(descriptor: fd)
    }

    deinit { Darwin.close(descriptor) }
}
