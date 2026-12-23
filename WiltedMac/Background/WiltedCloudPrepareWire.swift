import Foundation

/// What the tracker reports about one prepare row.
enum WiltedCloudPrepareState: Equatable, Sendable {
    case waitingForLimit
    case starting
    case running(stage: String?)
    case downloading
    case saving
    case ready
    case failed(code: String)
    case discarded
}

/// Another route that takes over this episode.
enum WiltedCloudPrepareHandOver: String, Equatable, Sendable {
    case uploadPath
    case thisMac
    case limitTakeover
}

enum WiltedCloudPrepareSaveOutcome: Equatable, Sendable {
    case saved
    case superseded
    /// This result can never be saved, so downloading it again would only cost
    /// more. Throw instead for anything that may work later.
    case unusable
}

/// One built start document: the prepare request and the worker's cloud config.
struct WiltedCloudPrepareStart: @unchecked Sendable {
    let requestID: String
    let prepareRequest: Data
    let modelRequests: Int
    let cloudTranscript: [String: Any]

    init(requestID: String, prepareRequest: Data, modelRequests: Int, cloudTranscript: [String: Any]) {
        self.requestID = requestID
        self.prepareRequest = prepareRequest
        self.modelRequests = modelRequests
        self.cloudTranscript = cloudTranscript
    }
}

/// Everything the tracker needs from the app, the store and the worker.
struct WiltedCloudPrepareHost: Sendable {
    var makeStart: @Sendable (_ episodeID: String, _ requestID: String, _ audioSeconds: Double) async throws -> WiltedCloudPrepareStart
    /// Must also succeed for `old == new` when the ticket holds that ID: it is
    /// how a restart interrupted by a quit asks which ID the ticket holds.
    var rebind: @Sendable (_ episodeID: String, _ old: String, _ new: String) async throws -> Bool
    var askWorker: @Sendable (_ request: Data) async throws -> Data
    /// Must move the answer's audio file before returning `.saved`.
    var save: @Sendable (_ episodeID: String, _ requestID: String, _ answer: Data) async throws -> WiltedCloudPrepareSaveOutcome
    var handOver: @Sendable (_ episodeID: String, _ requestID: String, _ route: WiltedCloudPrepareHandOver) async -> Void
    var report: @Sendable (_ episodeID: String, _ requestID: String, _ state: WiltedCloudPrepareState) async -> Void

    init(
        makeStart: @escaping @Sendable (_ episodeID: String, _ requestID: String, _ audioSeconds: Double) async throws -> WiltedCloudPrepareStart,
        rebind: @escaping @Sendable (_ episodeID: String, _ old: String, _ new: String) async throws -> Bool,
        askWorker: @escaping @Sendable (_ request: Data) async throws -> Data,
        save: @escaping @Sendable (_ episodeID: String, _ requestID: String, _ answer: Data) async throws -> WiltedCloudPrepareSaveOutcome,
        handOver: @escaping @Sendable (_ episodeID: String, _ requestID: String, _ route: WiltedCloudPrepareHandOver) async -> Void,
        report: @escaping @Sendable (_ episodeID: String, _ requestID: String, _ state: WiltedCloudPrepareState) async -> Void
    ) {
        self.makeStart = makeStart
        self.rebind = rebind
        self.askWorker = askWorker
        self.save = save
        self.handOver = handOver
        self.report = report
    }
}

/// The worker's answer to one `cloud-start`.
enum WiltedCloudPrepareStartAnswer: Equatable, Sendable {
    case started(executionName: String, imageDigest: String?, taskTimeoutSeconds: Int?, repeated: Bool)
    case unknown
    case discarded
    case failed(code: String, submitted: Bool)
    case unreadable

    static func parse(_ data: Data?) -> WiltedCloudPrepareStartAnswer {
        guard let object = WiltedCloudPrepareJSON.object(data),
              let ok = WiltedCloudPrepareJSON.bool(object["ok"]) else { return .unreadable }
        if ok {
            switch object["state"] as? String {
            case "started":
                guard let name = object["executionName"] as? String,
                      name.wholeMatch(of: #/[a-z][a-z0-9-]{0,62}/#) != nil else { return .unknown }
                let digest = object["imageDigest"] as? String
                let timeout = WiltedCloudPrepareJSON.integer(object["taskTimeoutSeconds"])
                let repeated = WiltedCloudPrepareJSON.bool(object["repeated"]) ?? false
                return .started(executionName: name, imageDigest: digest,
                                taskTimeoutSeconds: timeout, repeated: repeated)
            case "start-unknown":
                return .unknown
            case "discarded":
                return .discarded
            default:
                return .unreadable
            }
        }
        let code = (object["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "cloud-job-failed"
        guard let submitted = WiltedCloudPrepareJSON.bool(object["submitted"]), submitted == false else {
            return .unreadable
        }
        return .failed(code: code, submitted: false)
    }
}

struct WiltedCloudPrepareCheckRun: Sendable {
    var state: String
    var stage: String?
    var failure: String?
    var claimedExecution: String?
    var discarded: Bool
    var executions: [WiltedCloudPrepareExecution]
    var usage: [WiltedCloudPrepareUsage]?
    var unansweredRequests: Int?
    var outputByteCount: Int?
    var audioSeconds: Double?
}

enum WiltedCloudPrepareCheckAnswer: Sendable {
    case runs([String: WiltedCloudPrepareCheckRun])
    case unreadable

    static func parse(_ data: Data?) -> WiltedCloudPrepareCheckAnswer {
        guard let object = WiltedCloudPrepareJSON.object(data),
              WiltedCloudPrepareJSON.bool(object["ok"]) == true,
              let rawRuns = object["runs"] as? [String: Any] else { return .unreadable }
        var runs: [String: WiltedCloudPrepareCheckRun] = [:]
        for (requestID, value) in rawRuns {
            guard let raw = value as? [String: Any], let state = raw["state"] as? String else {
                return .unreadable
            }
            runs[requestID] = WiltedCloudPrepareCheckRun(
                state: state,
                stage: raw["stage"] as? String,
                failure: raw["failure"] as? String,
                claimedExecution: raw["claimedExecution"] as? String,
                discarded: WiltedCloudPrepareJSON.bool(raw["discarded"]) ?? false,
                executions: WiltedCloudPrepareJSON.executions(raw["executions"]),
                usage: WiltedCloudPrepareJSON.usage(raw["usage"]),
                unansweredRequests: WiltedCloudPrepareJSON.integer(raw["unansweredRequests"]),
                outputByteCount: WiltedCloudPrepareJSON.integer(raw["outputByteCount"]),
                audioSeconds: WiltedCloudPrepareJSON.double(raw["audioSeconds"]))
        }
        return .runs(runs)
    }
}

struct WiltedCloudPrepareCollectAnswer: Equatable, Sendable {
    let ok: Bool
    let code: String?
    let bytesTransferred: Int?

    static func parse(_ data: Data?) -> WiltedCloudPrepareCollectAnswer? {
        guard let object = WiltedCloudPrepareJSON.object(data),
              let ok = WiltedCloudPrepareJSON.bool(object["ok"]) else { return nil }
        return WiltedCloudPrepareCollectAnswer(
            ok: ok, code: object["code"] as? String,
            bytesTransferred: WiltedCloudPrepareJSON.integer(object["bytesTransferred"]))
    }
}

struct WiltedCloudPrepareDiscardAnswer: Equatable, Sendable {
    let ok: Bool
    let code: String?
    let state: String?
    let executions: [WiltedCloudPrepareExecution]

    static func parse(_ data: Data?) -> WiltedCloudPrepareDiscardAnswer? {
        guard let object = WiltedCloudPrepareJSON.object(data),
              let ok = WiltedCloudPrepareJSON.bool(object["ok"]) else { return nil }
        return WiltedCloudPrepareDiscardAnswer(
            ok: ok, code: object["code"] as? String, state: object["state"] as? String,
            executions: WiltedCloudPrepareJSON.executions(object["executions"]))
    }
}

/// Bounded JSON readers shared by the prepare wire answers.
enum WiltedCloudPrepareJSON {
    /// The job and the worker allow a 16 MiB result, `cloud-collect` wraps the
    /// whole of it, and re-encoded JSON can grow. A smaller limit would read a
    /// long episode as unreadable and pay to download it again and again.
    static let maximumAnswerBytes = 32 * 1024 * 1024

    static func object(_ data: Data?) -> [String: Any]? {
        guard let data, !data.isEmpty, data.count <= maximumAnswerBytes,
              let raw = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return raw as? [String: Any]
    }

    static func data(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func bool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            return nil
        }
        return number.boolValue
    }

    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let double = number.doubleValue
        guard double.isFinite, double >= 0, double <= Double(Int32.max) else { return nil }
        return number.intValue
    }

    static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    static func executions(_ value: Any?) -> [WiltedCloudPrepareExecution] {
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let name = row["name"] as? String else { return nil }
            return WiltedCloudPrepareExecution(
                name: name,
                startedAt: double(row["startedAt"]).map(Date.init(timeIntervalSince1970:)),
                completedAt: double(row["completedAt"]).map(Date.init(timeIntervalSince1970:)),
                state: row["state"] as? String)
        }
    }

    static func usage(_ value: Any?) -> [WiltedCloudPrepareUsage]? {
        guard let value, !(value is NSNull) else { return nil }
        guard let rows = value as? [[String: Any]] else { return nil }
        var parsed: [WiltedCloudPrepareUsage] = []
        for row in rows {
            let prompt = row["promptTokens"] == nil ? 0 : integer(row["promptTokens"])
            let answer = row["answerTokens"] == nil ? 0 : integer(row["answerTokens"])
            let thinking = row["thinkingTokens"] == nil ? 0 : integer(row["thinkingTokens"])
            guard let prompt, let answer, let thinking else { return nil }
            parsed.append(WiltedCloudPrepareUsage(
                promptTokens: prompt, answerTokens: answer, thinkingTokens: thinking))
        }
        return parsed
    }

    static func requestID(in data: Data?) -> String? {
        object(data)?["requestID"] as? String
    }
}
