import Foundation
import XCTest
@testable import WiltedMac

let prepareBase = Date(timeIntervalSince1970: 1_800_000_000)
let prepareDigest = "sha256:" + String(repeating: "a", count: 64)

final class PrepareTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date = prepareBase) { current = start }
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

final class PrepareTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

final class PrepareTestLaunchAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: @Sendable (String, Bool) -> Data
    init(_ answer: @escaping @Sendable (String, Bool) -> Data) { self.answer = answer }
    func set(_ answer: @escaping @Sendable (String, Bool) -> Data) { lock.withLock { self.answer = answer } }
    func call(_ requestID: String, _ uncertain: Bool) -> Data {
        let handler = lock.withLock { answer }
        return handler(requestID, uncertain)
    }
}

/// Parks the tracker's result wait until the test says go.
actor PrepareTestGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
            arrivals.forEach { $0.resume() }
            arrivals = []
        }
    }

    /// Returns once something is parked in `wait()`.
    func entered() async {
        guard waiting.isEmpty else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

struct PrepareLaunchRecord: @unchecked Sendable {
    let request: [String: Any]
    let resultPath: URL
    let requestID: String
}

final class PrepareFakeLauncher: WiltedCloudStartLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private let root: URL
    private let answers: PrepareTestLaunchAnswers
    private var launchRecords: [PrepareLaunchRecord] = []
    private var results: [String: Data] = [:]
    private var held = false

    /// No answer and a live process until `releaseResults()`.
    func holdResults() { lock.withLock { held = true } }
    func releaseResults() { lock.withLock { held = false } }

    init(root: URL, answers: PrepareTestLaunchAnswers) {
        self.root = root
        self.answers = answers
    }

    var launches: [PrepareLaunchRecord] { lock.withLock { launchRecords } }
    var launchCount: Int { lock.withLock { launchRecords.count } }

    func newResultPath(requestID: String) throws -> URL {
        root.appendingPathComponent("\(requestID)-\(UUID().uuidString.lowercased()).json")
    }

    func launch(request: Data, resultPath: URL, requestID: String) throws -> WiltedCloudStartLaunch {
        let object = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any] ?? [:]
        let uncertain = WiltedCloudPrepareJSON.bool(object["uncertain"]) ?? false
        lock.withLock {
            launchRecords.append(PrepareLaunchRecord(request: object, resultPath: resultPath, requestID: requestID))
        }
        let data = answers.call(requestID, uncertain)
        lock.withLock { results[resultPath.path] = data }
        return WiltedCloudStartLaunch(resultPath: resultPath, processID: 0)
    }

    func readResult(at url: URL) -> Data? { lock.withLock { held ? nil : results[url.path] } }
    func isProcessAlive(_ processID: Int32) -> Bool { lock.withLock { held } }
    func removeResult(at url: URL) { _ = lock.withLock { results.removeValue(forKey: url.path) } }
    func resultFiles() -> [URL] { lock.withLock { results.keys.sorted().map { URL(fileURLWithPath: $0) } } }

    /// An answer file an earlier process left behind.
    func plantResult(_ data: Data, requestID: String) {
        let url = root.appendingPathComponent("\(requestID)-\(UUID().uuidString.lowercased()).json")
        lock.withLock { results[url.path] = data }
    }
    func cleanupLeftovers(activeRequestIDs: Set<String>, now: Date) {}
}

final class PrepareTestHost: @unchecked Sendable {
    private let lock = NSLock()
    let digest = prepareDigest
    private var makeStartLog: [(String, String, Double)] = []
    private var rebindLog: [(String, String, String)] = []
    private var workerLog: [[String: Any]] = []
    private var saveLog: [(String, String, Data)] = []
    private var handOverLog: [(String, String, WiltedCloudPrepareHandOver)] = []
    private var reportLog: [(String, String, WiltedCloudPrepareState)] = []
    private var tickets: [String: String] = [:]
    private var modelRequestsValue = 1
    private var rebindResultValue = true
    private var rebindThrowsValue = false
    private var heldTicketValue: String?
    private var handOverGateValue: PrepareTestGate?
    private var onReportValue: (@Sendable (String, WiltedCloudPrepareState) async -> Void)?
    private var saveOutcomeValue: WiltedCloudPrepareSaveOutcome = .saved
    private var saveThrowsValue = false
    private var makeStartThrowsValue = false
    private var workerHandler: @Sendable ([String: Any]) throws -> Data = { _ in
        throw NSError(domain: "unset", code: 1)
    }

    var makeStartCalls: [(String, String, Double)] { lock.withLock { makeStartLog } }
    var rebindCalls: [(String, String, String)] { lock.withLock { rebindLog } }
    var workerRequests: [[String: Any]] { lock.withLock { workerLog } }
    var saveCalls: [(String, String, Data)] { lock.withLock { saveLog } }
    var handOvers: [(String, String, WiltedCloudPrepareHandOver)] { lock.withLock { handOverLog } }
    var reports: [(String, String, WiltedCloudPrepareState)] { lock.withLock { reportLog } }
    var ticket: [String: String] { lock.withLock { tickets } }

    func setModelRequests(_ value: Int) { lock.withLock { modelRequestsValue = value } }
    func setRebindResult(_ value: Bool) { lock.withLock { rebindResultValue = value } }
    func setRebindThrows(_ value: Bool) { lock.withLock { rebindThrowsValue = value } }
    /// Makes `rebind` answer like a real ticket that holds this request ID.
    func setHeldTicket(_ value: String?) { lock.withLock { heldTicketValue = value } }
    /// Parks every later hand-over, standing in for a quit during it.
    func setHandOverGate(_ gate: PrepareTestGate?) { lock.withLock { handOverGateValue = gate } }
    func setOnReport(_ action: (@Sendable (String, WiltedCloudPrepareState) async -> Void)?) {
        lock.withLock { onReportValue = action }
    }
    func setSaveOutcome(_ value: WiltedCloudPrepareSaveOutcome) { lock.withLock { saveOutcomeValue = value } }
    func setSaveThrows(_ value: Bool) { lock.withLock { saveThrowsValue = value } }
    func setMakeStartThrows(_ value: Bool) { lock.withLock { makeStartThrowsValue = value } }
    func setWorker(_ handler: @escaping @Sendable ([String: Any]) throws -> Data) {
        lock.withLock { workerHandler = handler }
    }

    func host() -> WiltedCloudPrepareHost {
        WiltedCloudPrepareHost(
            makeStart: { [self] episodeID, requestID, audioSeconds in
                let (count, currentDigest, shouldThrow) = lock.withLock { () -> (Int, String, Bool) in
                    makeStartLog.append((episodeID, requestID, audioSeconds))
                    return (modelRequestsValue, digest, makeStartThrowsValue)
                }
                if shouldThrow { throw NSError(domain: "makeStart", code: 1) }
                let prepare: [String: Any] = [
                    "schema": 1, "enclosureAddress": "https://media.example.test/episode.mp3",
                    "audioSeconds": audioSeconds, "tokenBudget": 100_000, "options": [String: Any](),
                ]
                let data = try JSONSerialization.data(withJSONObject: prepare)
                return WiltedCloudPrepareStart(
                    requestID: requestID, prepareRequest: data, modelRequests: count,
                    cloudTranscript: [
                        "bucket": "wilted-test-bucket", "job": "wilted-prepare",
                        "region": "us-central1", "imageDigest": currentDigest,
                        "storeDirectory": "/tmp/wilted-cloud-store",
                    ])
            },
            rebind: { [self] episodeID, old, new in
                try lock.withLock {
                    rebindLog.append((episodeID, old, new))
                    if rebindThrowsValue { throw NSError(domain: "rebind", code: 1) }
                    let holds = heldTicketValue.map { $0 == old } ?? rebindResultValue
                    if holds {
                        tickets[episodeID] = new
                        if heldTicketValue != nil { heldTicketValue = new }
                    }
                    return holds
                }
            },
            askWorker: { [self] data in
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                let handler = lock.withLock { () -> (@Sendable ([String: Any]) throws -> Data) in
                    workerLog.append(object)
                    return workerHandler
                }
                return try handler(object)
            },
            save: { [self] episodeID, requestID, answer in
                let (outcome, shouldThrow) = lock.withLock { () -> (WiltedCloudPrepareSaveOutcome, Bool) in
                    saveLog.append((episodeID, requestID, answer))
                    return (saveOutcomeValue, saveThrowsValue)
                }
                if shouldThrow { throw NSError(domain: "save", code: 1) }
                return outcome
            },
            handOver: { [self] episodeID, requestID, route in
                let gate = lock.withLock { () -> PrepareTestGate? in
                    handOverLog.append((episodeID, requestID, route))
                    return handOverGateValue
                }
                await gate?.wait()
            },
            report: { [self] episodeID, requestID, state in
                let action = lock.withLock { () -> (@Sendable (String, WiltedCloudPrepareState) async -> Void)? in
                    reportLog.append((episodeID, requestID, state))
                    return onReportValue
                }
                await action?(requestID, state)
            }
        )
    }
}

func prepareJSON(_ object: [String: Any]) -> Data {
    try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
}

func startedAnswer(_ name: String) -> Data {
    prepareJSON([
        "ok": true, "operation": "cloud-start", "protocolVersion": 2,
        "state": "started", "executionName": name, "repeated": false,
        "imageDigest": prepareDigest, "taskTimeoutSeconds": 2_160,
    ])
}

func unknownStartAnswer() -> Data {
    prepareJSON([
        "ok": true, "operation": "cloud-start", "protocolVersion": 2,
        "state": "start-unknown", "executionName": NSNull(), "repeated": false,
        "imageDigest": prepareDigest, "taskTimeoutSeconds": 2_160,
    ])
}

func failedStartAnswer(_ code: String) -> Data {
    prepareJSON([
        "ok": false, "operation": "cloud-start", "protocolVersion": 2,
        "code": code, "message": "failed", "submitted": false,
    ])
}

func executionRow(
    name: String, start: Date, end: Date?, state: String = "succeeded"
) -> [String: Any] {
    [
        "name": name,
        "createdAt": start.timeIntervalSince1970,
        "startedAt": start.timeIntervalSince1970,
        "completedAt": end.map { $0.timeIntervalSince1970 as Any } ?? NSNull(),
        "state": state,
    ]
}

func finishedRun(
    executions: [[String: Any]], usage: [[String: Any]]? = [],
    unanswered: Int? = 0, stage: String? = nil
) -> [String: Any] {
    [
        "state": "finished", "stage": stage.map { $0 as Any } ?? NSNull(), "failure": NSNull(),
        "claimedExecution": NSNull(), "discarded": false, "executions": executions,
        "usage": usage.map { $0 as Any } ?? NSNull(),
        "unansweredRequests": unanswered.map { $0 as Any } ?? NSNull(),
        "outputByteCount": 1_000, "audioSeconds": 600,
    ]
}

func failedRun(
    _ code: String, executions: [[String: Any]], usage: [[String: Any]]? = nil,
    unanswered: Int? = nil
) -> [String: Any] {
    [
        "state": "failed", "stage": NSNull(), "failure": code, "claimedExecution": NSNull(),
        "discarded": false, "executions": executions,
        "usage": usage.map { $0 as Any } ?? NSNull(),
        "unansweredRequests": unanswered.map { $0 as Any } ?? NSNull(),
        "outputByteCount": NSNull(), "audioSeconds": NSNull(),
    ]
}

func checkResponse(_ runs: [String: [String: Any]]) -> Data {
    prepareJSON(["ok": true, "operation": "cloud-check", "protocolVersion": 2, "runs": runs])
}

func collectAnswer(ok: Bool, bytes: Int, code: String? = nil) -> Data {
    if ok {
        return prepareJSON([
            "ok": true, "operation": "cloud-collect", "protocolVersion": 2,
            "requestID": "x", "bytesTransferred": bytes, "result": [String: Any](),
            "audioPath": "/tmp/x.mp3",
        ])
    }
    return prepareJSON([
        "ok": false, "operation": "cloud-collect", "protocolVersion": 2,
        "code": code ?? "cloud-job-failed", "message": "failed", "bytesTransferred": bytes,
    ])
}

func discardAnswer(ok: Bool, executions: [[String: Any]] = []) -> Data {
    if ok {
        return prepareJSON([
            "ok": true, "operation": "cloud-discard", "protocolVersion": 2,
            "requestID": "x", "state": "discarded", "executions": executions,
        ])
    }
    return prepareJSON([
        "ok": false, "operation": "cloud-discard", "protocolVersion": 2,
        "code": "discard-unfinished", "message": "unfinished",
    ])
}

