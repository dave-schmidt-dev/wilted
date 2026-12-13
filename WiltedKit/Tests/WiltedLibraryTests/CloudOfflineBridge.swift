import Foundation
@testable import WiltedLibrary

/// One pinned, network-disabled Linux server process for signed Swift interop tests.
final class CloudOfflineBridge: CloudRequestTransport, @unchecked Sendable {
    private static let image = "python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016"
    private static let frameLimit = 3_000_000

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let lock = NSLock()
    private var closed = false
    private var outputBuffer = Data()
    private(set) var journeyEvidence: CloudBridgeReady? = nil
    private var mediaRangeRequests = 0
    private var mediaRangeBytes = 0
    private var catalogRequests = 0
    private var macRequests = 0
    private var phoneRequests = 0

    var journeyMetrics: CloudBridgeMetrics {
        lock.withLock {
            CloudBridgeMetrics(mediaRangeRequests: mediaRangeRequests,
                               mediaRangeBytes: mediaRangeBytes, catalogRequests: catalogRequests,
                               macRequests: macRequests, phoneRequests: phoneRequests)
        }
    }

    init(repositoryRoot: URL, issuerPublicKey: Data, macOwnerPublicKey: Data,
         iosListenerPublicKey: Data? = nil, cloudJourney: Bool = false) throws {
        guard issuerPublicKey.count == 32, macOwnerPublicKey.count == 32,
              iosListenerPublicKey == nil || iosListenerPublicKey?.count == 32,
              !cloudJourney || iosListenerPublicKey != nil else {
            throw CloudOfflineBridgeError.invalidSetup
        }
        let server = repositoryRoot.appendingPathComponent("Server", isDirectory: true).standardizedFileURL
        let fixture = repositoryRoot.appendingPathComponent("contracts/fixtures/cloud-parity.json").standardizedFileURL
        let wheels = repositoryRoot.appendingPathComponent(".build/cloud-server/wheels", isDirectory: true).standardizedFileURL
        let preflightName = cloudJourney ? "test-cloud-journey.sh" : "test-cloud-server.sh"
        let preflight = repositoryRoot.appendingPathComponent("tests/\(preflightName)").standardizedFileURL
        let speechWheels = repositoryRoot.appendingPathComponent(".build/cloud-server/speech-wheels",
                                                                 isDirectory: true).standardizedFileURL
        let model = repositoryRoot.appendingPathComponent(".build/cloud-server/model", isDirectory: true)
            .standardizedFileURL
        let sample = repositoryRoot.appendingPathComponent(".build/cloud-server/sample.raw").standardizedFileURL
        guard FileManager.default.fileExists(atPath: server.appendingPathComponent("test_transport.py").path),
              FileManager.default.fileExists(atPath: fixture.path),
              FileManager.default.fileExists(atPath: preflight.path),
              !cloudJourney || (FileManager.default.fileExists(atPath: speechWheels.path)
                  && FileManager.default.fileExists(atPath: model.path)
                  && FileManager.default.fileExists(atPath: sample.path)) else {
            throw CloudOfflineBridgeError.preflightFailed(
                "Offline cloud test files are missing; restore the checkout and rerun the Swift interop test."
            )
        }
        let dockerEndpoint = try Self.runPreflight(preflight, repositoryRoot: repositoryRoot.standardizedFileURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var arguments = [
            "docker", "run", "--rm", "-i", "--init", "--stop-timeout", "5",
            "--pull=never", "--platform", "linux/amd64", "--network", "none", "--read-only",
            "--user", "65534:65534", "--cap-drop", "ALL",
            "--security-opt", "no-new-privileges",
            "--cpus=2", "--memory=4g", "--pids-limit=64",
            "--tmpfs", "/work:rw,exec,nosuid,nodev,uid=65534,gid=65534,mode=0700,size=\(cloudJourney ? "700m" : "128m")",
            "--env", "PYTHONDONTWRITEBYTECODE=1", "--env", "TMPDIR=/work",
            "--env", "OMP_NUM_THREADS=2", "--env", "OPENBLAS_NUM_THREADS=2", "--env", "OMP_THREAD_LIMIT=2",
            "--mount", "type=bind,src=\(server.path),dst=/Server,readonly",
            "--mount", "type=bind,src=\(fixture.path),dst=/contracts/fixtures/cloud-parity.json,readonly",
            "--mount", "type=bind,src=\(wheels.path),dst=/wheels,readonly",
        ]
        if cloudJourney {
            arguments += [
                "--mount", "type=bind,src=\(speechWheels.path),dst=/speech-wheels,readonly",
                "--mount", "type=bind,src=\(model.path),dst=/model,readonly",
                "--mount", "type=bind,src=\(sample.path),dst=/fixture/sample.raw,readonly",
            ]
        }
        arguments += ["--workdir", "/", Self.image, "python", "-I", "-B", "/Server/bootstrap.py",
                      cloudJourney ? "--cloud-journey" : "--stdio-bridge"]
        process.arguments = arguments
        var dockerEnvironment = ProcessInfo.processInfo.environment
        for name in ["DOCKER_CONTEXT", "DOCKER_HOST", "DOCKER_TLS_VERIFY", "DOCKER_CERT_PATH"] {
            dockerEnvironment.removeValue(forKey: name)
        }
        // Force the exact local endpoint verified by the shared preflight.
        dockerEnvironment["DOCKER_HOST"] = dockerEndpoint
        process.environment = dockerEnvironment
        process.standardInput = Pipe()
        process.standardOutput = Pipe()
        process.standardError = FileHandle.standardError
        guard let inputPipe = process.standardInput as? Pipe,
              let outputPipe = process.standardOutput as? Pipe else {
            throw CloudOfflineBridgeError.runtimeUnavailable
        }
        self.process = process
        self.input = inputPipe.fileHandleForWriting
        self.output = outputPipe.fileHandleForReading
        do { try process.run() }
        catch { throw CloudOfflineBridgeError.runtimeUnavailable }

        var deviceKeys = ["mac-fixture-owner": Self.base64URL(macOwnerPublicKey)]
        if let iosListenerPublicKey {
            deviceKeys["ios-fixture-listener"] = Self.base64URL(iosListenerPublicKey)
        }
        let setup = CloudBridgeSetup(issuerPublicKey: Self.base64URL(issuerPublicKey), deviceKeys: deviceKeys)
        do {
            try writeFrame(setup)
            let ready = try JSONDecoder().decode(CloudBridgeReady.self,
                                                from: readFrame(timeout: cloudJourney ? 300 : 120))
            guard ready.ready, !cloudJourney || ready.journey == "awaiting-activation" else {
                throw CloudOfflineBridgeError.runtimeUnavailable
            }
            self.journeyEvidence = ready
        } catch {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            throw error
        }
    }

    deinit { close() }

    func send(_ request: CloudHTTPRequest) async throws -> CloudHTTPResponse {
        try await Task.detached(priority: .utility) { try self.sendSynchronously(request) }.value
    }

    func prepareAfterActivation() throws -> CloudBridgeReady {
        try sendJourneyControl("advance_and_prepare", expectedJourney: "prepared")
    }

    func completeAfterReturn() throws -> CloudBridgeReady {
        try sendJourneyControl("complete_after_return", expectedJourney: "complete")
    }

    func close() {
        let shouldWait = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            try? input.close()
            return true
        }
        guard shouldWait, process.isRunning else { return }
        let runningProcess = process
        let stopped = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            runningProcess.waitUntilExit()
            stopped.signal()
        }
        if stopped.wait(timeout: .now() + 10) != .success {
            runningProcess.terminate()
            _ = stopped.wait(timeout: .now() + 2)
        }
    }

    private func sendSynchronously(_ request: CloudHTTPRequest) throws -> CloudHTTPResponse {
        try lock.withLock {
            guard !closed else { throw CloudOfflineBridgeError.closed }
            let frame = CloudBridgeRequest(method: request.method, origin: request.origin, path: request.path,
                                           headers: request.headers.map { [$0.name, $0.value] },
                                           body: Self.base64URL(request.body))
            try writeFrame(frame)
            let response = try JSONDecoder().decode(CloudBridgeResponse.self, from: readFrame(timeout: 30))
            guard (100...599).contains(response.status), let body = Self.decodeBase64URL(response.body),
                  response.headers.allSatisfy({ pair in pair.count == 2
                      && pair[0].utf8.count <= 128 && pair[1].utf8.count <= 4096 }) else {
                throw CloudOfflineBridgeError.invalidResponse
            }
            let headers = response.headers.map { CloudHeader(name: $0[0], value: $0[1]) }
            let deviceID = request.headers.first {
                $0.name.caseInsensitiveCompare("x-wilted-device-id") == .orderedSame
            }?.value
            if deviceID == "mac-fixture-owner" { macRequests += 1 }
            if deviceID == "ios-fixture-listener" { phoneRequests += 1 }
            if request.path == "/v1/catalog" { catalogRequests += 1 }
            if request.path == "/v1/media" && response.status == 206 {
                mediaRangeRequests += 1
                mediaRangeBytes += body.count
            }
            return CloudHTTPResponse(status: response.status, body: body, headers: headers)
        }
    }

    private func sendJourneyControl(_ name: String, expectedJourney: String) throws -> CloudBridgeReady {
        try lock.withLock {
            guard !closed else { throw CloudOfflineBridgeError.closed }
            try writeFrame(CloudBridgeControl(control: name))
            let reply = try JSONDecoder().decode(CloudBridgeControlReply.self, from: readFrame(timeout: 300))
            guard reply.accepted, reply.control == name, let evidence = reply.evidence,
                  evidence.ready, evidence.journey == expectedJourney else {
                throw CloudOfflineBridgeError.controlRejected(reply.errorCode ?? "invalid control response")
            }
            journeyEvidence = evidence
            return evidence
        }
    }

    private func writeFrame<Value: Encodable>(_ value: Value) throws {
        var frame = try CloudWireEncoding.encode(value)
        guard frame.count <= Self.frameLimit else { throw CloudOfflineBridgeError.invalidResponse }
        frame.append(0x0A)
        let bytes = frame
        let result = CloudBridgeWriteResult()
        let completed = DispatchGroup()
        completed.enter()
        DispatchQueue.global(qos: .utility).async {
            do {
                try self.input.write(contentsOf: bytes)
                result.finish(.success(()))
            } catch {
                result.finish(.failure(error))
            }
            completed.leave()
        }
        guard completed.wait(timeout: .now() + 30) == .success else {
            if process.isRunning { process.terminate() }
            _ = completed.wait(timeout: .now() + 2)
            throw CloudOfflineBridgeError.timeout
        }
        do { try result.value().get() }
        catch { throw CloudOfflineBridgeError.transportFailure }
    }

    private func readFrame(timeout: TimeInterval) throws -> Data {
        let result = CloudFrameReadResult()
        let completed = DispatchGroup()
        completed.enter()
        DispatchQueue.global(qos: .utility).async {
            do { result.finish(.success(try self.readFrameBlocking())) }
            catch { result.finish(.failure(error)) }
            completed.leave()
        }
        guard completed.wait(timeout: .now() + timeout) == .success else {
            if process.isRunning { process.terminate() }
            _ = completed.wait(timeout: .now() + 2)
            throw CloudOfflineBridgeError.timeout
        }
        do { return try result.value().get() }
        catch let error as CloudOfflineBridgeError { throw error }
        catch { throw CloudOfflineBridgeError.transportFailure }
    }

    private func readFrameBlocking() throws -> Data {
        while outputBuffer.count <= Self.frameLimit {
            if let newline = outputBuffer.firstIndex(of: 0x0A) {
                guard newline == outputBuffer.index(before: outputBuffer.endIndex) else {
                    throw CloudOfflineBridgeError.invalidResponse
                }
                let frame = Data(outputBuffer[..<newline])
                outputBuffer.removeAll(keepingCapacity: true)
                return frame
            }
            let chunk = output.availableData
            guard !chunk.isEmpty else { throw CloudOfflineBridgeError.transportFailure }
            outputBuffer.append(chunk)
        }
        throw CloudOfflineBridgeError.invalidResponse
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ value: String) -> Data? {
        guard value.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
            || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        let normalized = value.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padded = normalized + String(repeating: "=", count: (4 - normalized.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), base64URL(data) == value else { return nil }
        return data
    }

    private static func runPreflight(_ script: URL, repositoryRoot: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, "--preflight-endpoint"]
        process.currentDirectoryURL = repositoryRoot
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let errors = Pipe()
        process.standardError = errors
        var environment = ProcessInfo.processInfo.environment
        environment["WILTED_BOUNDED_ENTRY"] = "1"
        process.environment = environment

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() }
        catch {
            throw CloudOfflineBridgeError.preflightFailed(
                "Cannot start the offline cloud preflight; run tests/test-cloud-server.sh --preflight-only."
            )
        }
        guard exited.wait(timeout: .now() + 20) == .success else {
            if process.isRunning { process.terminate() }
            _ = exited.wait(timeout: .now() + 2)
            throw CloudOfflineBridgeError.preflightFailed(
                "Offline cloud preflight timed out; run tests/test-cloud-server.sh --preflight-only for prerequisites."
            )
        }
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw CloudOfflineBridgeError.preflightFailed(
                message.isEmpty ? "Offline cloud preflight failed; run tests/test-cloud-server.sh --preflight-only." : message
            )
        }
        let endpoint = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard endpoint.hasPrefix("unix:///"), !endpoint.contains("\n"), !endpoint.contains("\r") else {
            throw CloudOfflineBridgeError.preflightFailed(
                "Offline cloud preflight did not return a local Docker socket; run tests/test-cloud-server.sh --preflight-only."
            )
        }
        return endpoint
    }
}

private enum CloudOfflineBridgeError: Error, LocalizedError {
    case invalidSetup
    case runtimeUnavailable
    case preflightFailed(String)
    case closed
    case invalidResponse
    case transportFailure
    case timeout
    case controlRejected(String)

    var errorDescription: String? {
        if case let .preflightFailed(message) = self { return message }
        return nil
    }
}

private final class CloudFrameReadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Data, Error>?

    func finish(_ value: Result<Data, Error>) { lock.withLock { result = value } }
    func value() -> Result<Data, Error> {
        lock.withLock { result ?? .failure(CloudOfflineBridgeError.transportFailure) }
    }
}

private final class CloudBridgeWriteResult: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?

    func finish(_ value: Result<Void, Error>) { lock.withLock { result = value } }
    func value() -> Result<Void, Error> {
        lock.withLock { result ?? .failure(CloudOfflineBridgeError.transportFailure) }
    }
}

private struct CloudBridgeSetup: Encodable {
    let issuerPublicKey: String
    let deviceKeys: [String: String]
}

struct CloudBridgeReady: Decodable {
    let ready: Bool
    let journey: String?
    let renderCount: Int?
    let duplicatePoll: Bool?
    let revisionCount: Int?
    let sourceFetchCount: Int?
    let feedFetchCount: Int?
    let catalogEmpty: Bool?
    let scope: PreparationAuthorityScope?
    let episodeID: String?
    let revisionID: String?
    let manifestSHA256: String?
    let sha256: String?
    let byteCount: Int?
    let durationSeconds: Double?
    let sourceSHA256: String?
    let sponsorVariant: String?
    let returnedLocal: Bool?
    let noWorkAfterReturn: Bool?
    let lostReturnAcknowledgementRecovered: Bool?
}

private struct CloudBridgeControl: Encodable {
    let control: String
}

private struct CloudBridgeControlReply: Decodable {
    let accepted: Bool
    let control: String?
    let errorCode: String?
    let evidence: CloudBridgeReady?
}

struct CloudBridgeMetrics: Equatable {
    let mediaRangeRequests: Int
    let mediaRangeBytes: Int
    let catalogRequests: Int
    let macRequests: Int
    let phoneRequests: Int
}

private struct CloudBridgeRequest: Encodable {
    let method: String
    let origin: String
    let path: String
    let headers: [[String]]
    let body: String
}

private struct CloudBridgeResponse: Decodable {
    let status: Int
    let headers: [[String]]
    let body: String
}
