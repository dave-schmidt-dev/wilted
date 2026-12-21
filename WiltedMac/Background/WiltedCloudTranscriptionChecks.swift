import Darwin
import Foundation
import WiltedProducer

/// What one `gcloud` call produced. Output is used only to classify a failure
/// or to read a value; it is never stored, logged or shown.
enum WiltedGcloudResponse: Equatable, Sendable {
    case notInstalled
    case timedOut
    case finished(status: Int32, stdout: String, stderr: String)

    static func ok(_ stdout: String = "") -> Self { .finished(status: 0, stdout: stdout, stderr: "") }
    static func failure(_ stderr: String, status: Int32 = 1) -> Self {
        .finished(status: status, stdout: "", stderr: stderr)
    }
}

/// Runs `gcloud` with arguments and a time limit. Production uses
/// `WiltedGcloudProcess`; tests inject a fake and never start a process.
typealias WiltedGcloudRunner = @Sendable (_ arguments: [String], _ timeout: TimeInterval) async -> WiltedGcloudResponse

/// Finds and runs the real `gcloud`, by absolute path like the worker does.
enum WiltedGcloudProcess {
    static let outputLimit = 65_536

    /// The first executable `gcloud` on `PATH` or in the usual install folders.
    /// A GUI app's `PATH` is short, so the common Homebrew and SDK folders are
    /// searched too.
    static func locate(environment: [String: String], home: URL, fileManager: FileManager = .default) -> String? {
        var folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        folders += [
            "/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/share/google-cloud-sdk/bin",
            "/usr/local/google-cloud-sdk/bin", home.appendingPathComponent("google-cloud-sdk/bin").path,
        ]
        for folder in folders where folder.hasPrefix("/") {
            let candidate = (folder as NSString).appendingPathComponent("gcloud")
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func runner(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> WiltedGcloudRunner {
        { arguments, timeout in
            guard let path = locate(environment: environment, home: home) else { return .notInstalled }
            return await Task.detached(priority: .utility) {
                run(path: path, arguments: arguments, timeout: timeout, environment: environment)
            }.value
        }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()

        func appendOut(_ data: Data) { lock.lock(); if out.count < outputLimit { out.append(data) }; lock.unlock() }
        func appendErr(_ data: Data) { lock.lock(); if err.count < outputLimit { err.append(data) }; lock.unlock() }
        func text() -> (String, String) {
            lock.lock()
            defer { lock.unlock() }
            return (String(decoding: out, as: UTF8.self), String(decoding: err, as: UTF8.self))
        }
    }

    private static func run(
        path: String, arguments: [String], timeout: TimeInterval, environment: [String: String]
    ) -> WiltedGcloudResponse {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment.merging(["CLOUDSDK_CORE_DISABLE_PROMPTS": "1"]) { _, new in new }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
        let collector = Collector()
        stdout.fileHandleForReading.readabilityHandler = { collector.appendOut($0.availableData) }
        stderr.fileHandleForReading.readabilityHandler = { collector.appendErr($0.availableData) }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return .notInstalled }
        defer {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            return .timedOut
        }
        // Stop the handlers, then drain to end of file so a last stderr line
        // (often the one that names the problem) is never dropped.
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        collector.appendOut(stdout.fileHandleForReading.readDataToEndOfFile())
        collector.appendErr(stderr.fileHandleForReading.readDataToEndOfFile())
        let (out, err) = collector.text()
        return .finished(status: process.terminationStatus, stdout: out, stderr: err)
    }
}

/// Where the owner's Cloud config lives and how it is read. The app model, the
/// readiness wiring and the Cloud checks all go through here, so none of them
/// builds the path or loads the file on its own.
enum WiltedCloudConfig {
    /// The config written by `scripts/cloud-transcription.py`, in the app state
    /// directory (the folder that holds the library).
    static func url(in stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName, isDirectory: false)
    }

    /// The valid config at `url`, or nil when it is missing or unreadable.
    static func current(at url: URL) -> PodcastCloudTranscriptionConfig? {
        PodcastCloudTranscriptionConfig.load(from: url)
    }

    static func current(in stateDirectory: URL) -> PodcastCloudTranscriptionConfig? {
        current(at: url(in: stateDirectory))
    }
}

/// The Cloud readiness checks for a window. Each is a plain `Check` with a
/// reason and a fix that names the exact command. No check logs or returns a
/// token, an account or a configuration value.
struct WiltedCloudTranscriptionChecks: Sendable {
    static let callTimeout: TimeInterval = 8
    static let setupCommand = PodcastCloudTranscriptionConfig.setupCommand
    static let loginCommand = "gcloud auth login"
    static let acceptedRoles: Set<String> = [
        "roles/run.developer", "roles/run.admin", "roles/run.invoker", "roles/editor", "roles/owner",
    ]
    static let installFix = "Install the Google Cloud CLI from cloud.google.com/sdk/docs/install, then run gcloud auth login."
    static let networkFix = "Check your internet connection, then check again."
    static let permissionFix = "Run \(setupCommand), or ask a project owner to grant roles/run.developer to your account."

    let configURL: URL
    /// The app state directory that holds `cloud-spend.jsonl`.
    let directory: URL
    let runner: WiltedGcloudRunner
    let caps: WiltedCloudSpendCaps
    /// The window these checks are for. Nil checks outside any window, where the
    /// per-window limit does not apply.
    let windowOpening: Date?
    let scratch: URL
    let now: @Sendable () -> Date

    init(
        configURL: URL, directory: URL, runner: @escaping WiltedGcloudRunner,
        caps: WiltedCloudSpendCaps = .defaults, windowOpening: Date? = nil,
        scratch: URL = FileManager.default.temporaryDirectory,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configURL = configURL
        self.directory = directory
        self.runner = runner
        self.caps = caps
        self.windowOpening = windowOpening
        self.scratch = scratch
        self.now = now
    }

    typealias Outcome = WiltedWindowReadiness.Outcome

    func checks() -> [WiltedWindowReadiness.Check] {
        let session = Session(self)
        return [
            .init(id: "cloud-gcloud", title: "Google Cloud CLI") { await session.installed() },
            .init(id: "cloud-login", title: "Google Cloud sign-in") { await session.login() },
            .init(id: "cloud-config", title: "Cloud setup") { await session.configuration() },
            .init(id: "cloud-job", title: "Cloud job") { await session.job() },
            .init(id: "cloud-bucket", title: "Cloud storage") { await session.bucket() },
            .init(id: "cloud-probe", title: "Cloud storage write") { await session.probe() },
            .init(id: "cloud-role", title: "Cloud permissions") { await session.role() },
            .init(id: "cloud-cap", title: "Cloud spending limit") { await session.headroom() },
        ]
    }

    /// Every Cloud check in order, as the single worst outcome. This is the
    /// answer a caller gets when it asks whether Cloud is ready as a whole.
    func combinedOutcome() async -> Outcome {
        var worst = Outcome.ready()
        for check in checks() {
            let outcome = await check.run()
            if outcome.status.rank > worst.status.rank { worst = outcome }
        }
        return worst
    }

    /// Whether a response says the sign-in, permission or network is the problem.
    enum Problem: Equatable, Sendable {
        case notInstalled, network, signIn, permission, notFound, other

        static func classify(_ response: WiltedGcloudResponse) -> Problem? {
            switch response {
            case .notInstalled: return .notInstalled
            case .timedOut: return .network
            case let .finished(status, _, stderr):
                guard status != 0 else { return nil }
                let text = stderr.lowercased()
                func has(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
                if has(["reauthenticat", "gcloud auth login", "do not currently have an active account",
                        "invalid_grant", "unauthenticated", "not logged in"]) { return .signIn }
                if has(["could not resolve", "network is unreachable", "name or service not known",
                        "connection refused", "connection reset", "timed out", "ssl", "offline",
                        "unable to reach"]) { return .network }
                if has(["permission denied", "permission_denied", "does not have", "forbidden", " 403", "(403)"]) {
                    return .permission
                }
                if has(["not found", "not_found", "does not exist", " 404", "(404)", "matched no objects"]) {
                    return .notFound
                }
                return .other
            }
        }
    }

    /// The outcome every check shares for a problem that is not its own.
    static func outcome(for problem: Problem, subject: String) -> Outcome {
        switch problem {
        case .notInstalled:
            return .failed("The gcloud command was not found.", fix: installFix)
        case .network:
            return .failed("\(subject) could not reach Google Cloud.", fix: networkFix)
        case .signIn:
            return .failed("Your Google Cloud sign-in is missing or has expired.", fix: loginCommand)
        case .permission:
            return .failed("\(subject) was refused: your account lacks permission.", fix: permissionFix)
        case .notFound:
            return .failed("\(subject) was not found in Google Cloud.", fix: setupCommand)
        case .other:
            return .failed("\(subject) failed with an unexpected gcloud error.",
                           fix: "Run \(setupCommand) status to see the details, then check again.")
        }
    }

    private actor Session {
        enum Account: Sendable {
            case signedIn(String)
            case failed(Outcome)
        }

        enum Job: Sendable {
            case found(imageDigest: String?)
            case failed(Outcome)
        }

        let owner: WiltedCloudTranscriptionChecks
        private var configLoaded = false
        private var cachedConfig: PodcastCloudTranscriptionConfig?
        private var accountTask: Task<Account, Never>?
        private var jobTask: Task<Job, Never>?

        init(_ owner: WiltedCloudTranscriptionChecks) { self.owner = owner }

        func config() -> PodcastCloudTranscriptionConfig? {
            if !configLoaded {
                cachedConfig = WiltedCloudConfig.current(at: owner.configURL)
                configLoaded = true
            }
            return cachedConfig
        }

        func call(_ arguments: [String], project: String? = nil) async -> WiltedGcloudResponse {
            let full = arguments + (project.map { ["--project", $0] } ?? [])
            return await owner.runner(full, WiltedCloudTranscriptionChecks.callTimeout)
        }

        private var needsSetup: Outcome {
            .failed("Cloud transcription is not set up, or its saved setup is unreadable.", fix: setupCommand)
        }

        private var setupCommand: String { WiltedCloudTranscriptionChecks.setupCommand }

        // MARK: Checks

        func installed() async -> Outcome {
            let response = await call(["version"])
            switch WiltedCloudTranscriptionChecks.Problem.classify(response) {
            case .notInstalled?: return WiltedCloudTranscriptionChecks.outcome(for: .notInstalled, subject: "gcloud")
            case .network?: return .failed("gcloud did not answer in time.", fix: WiltedCloudTranscriptionChecks.networkFix)
            case nil: return .ready()
            default: return .failed("gcloud did not run.", fix: WiltedCloudTranscriptionChecks.installFix)
            }
        }

        func login() async -> Outcome {
            switch await account() {
            case .signedIn: return .ready()
            case let .failed(outcome): return outcome
            }
        }

        func configuration() async -> Outcome {
            config() == nil ? needsSetup : .ready()
        }

        func job() async -> Outcome {
            guard let config = config() else { return needsSetup }
            switch await jobState(config) {
            case let .failed(outcome): return outcome
            case let .found(digest):
                guard let digest else {
                    return .failed("The deployed Cloud image has no readable digest.", fix: setupCommand)
                }
                guard digest == config.imageDigest else {
                    return .failed(
                        "The deployed Cloud image is not the one Wilted was set up with.", fix: setupCommand)
                }
                return .ready()
            }
        }

        func bucket() async -> Outcome {
            guard let config = config() else { return needsSetup }
            let response = await call(["storage", "ls", "gs://\(config.bucket)/"], project: config.project)
            guard let problem = WiltedCloudTranscriptionChecks.Problem.classify(response) else { return .ready() }
            return WiltedCloudTranscriptionChecks.outcome(for: problem, subject: "Listing the Cloud storage bucket")
        }

        func probe() async -> Outcome {
            guard let config = config() else { return needsSetup }
            let name = "gs://\(config.bucket)/probe/\(UUID().uuidString.lowercased()).txt"
            let local = owner.scratch.appendingPathComponent("wilted-cloud-probe-\(UUID().uuidString).txt")
            guard FileManager.default.createFile(
                atPath: local.path, contents: Data("wilted readiness probe".utf8), attributes: [.posixPermissions: 0o600]
            ) else {
                return .warning("Wilted could not write its temporary probe file.", fix: "Free some disk space, then check again.")
            }
            defer { try? FileManager.default.removeItem(at: local) }
            let upload = await call(["storage", "cp", local.path, name, "--quiet"], project: config.project)
            if let problem = WiltedCloudTranscriptionChecks.Problem.classify(upload) {
                if problem == .network { _ = await call(["storage", "rm", name, "--quiet"], project: config.project) }
                return WiltedCloudTranscriptionChecks.outcome(for: problem, subject: "Writing a test file to Cloud storage")
            }
            let removal = await call(["storage", "rm", name, "--quiet"], project: config.project)
            if let problem = WiltedCloudTranscriptionChecks.Problem.classify(removal) {
                var outcome = WiltedCloudTranscriptionChecks.outcome(for: problem, subject: "Deleting the test file from Cloud storage")
                if problem == .notFound { outcome = .failed("The test file vanished before it could be deleted.", fix: setupCommand) }
                return outcome
            }
            return .ready()
        }

        func role() async -> Outcome {
            guard let config = config() else { return needsSetup }
            let email: String
            switch await account() {
            case let .signedIn(value): email = value
            case let .failed(outcome): return outcome
            }
            let kind = email.hasSuffix(".gserviceaccount.com") ? "serviceAccount" : "user"
            let response = await call(
                ["projects", "get-iam-policy", config.project, "--flatten=bindings[].members",
                 "--filter=bindings.members:\(kind):\(email)", "--format=value(bindings.role)"])
            if let problem = WiltedCloudTranscriptionChecks.Problem.classify(response) {
                guard problem == .permission || problem == .other else {
                    return WiltedCloudTranscriptionChecks.outcome(for: problem, subject: "Reading your Cloud roles")
                }
                return .warning("Wilted could not read this project's roles.", fix: WiltedCloudTranscriptionChecks.permissionFix)
            }
            guard case let .finished(_, stdout, _) = response else { return .ready() }
            let roles = Set(stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
            guard !roles.isDisjoint(with: WiltedCloudTranscriptionChecks.acceptedRoles) else {
                return .failed(
                    "Your account has no role that can run the Cloud job.",
                    fix: WiltedCloudTranscriptionChecks.permissionFix)
            }
            return .ready()
        }

        func headroom() async -> Outcome {
            let ledger = WiltedCloudSpendLedger(directory: owner.directory)
            let totals: WiltedCloudSpendLedger.Totals
            do { totals = try await ledger.totals(windowOpening: owner.windowOpening, now: owner.now()) } catch {
                return .warning("Wilted could not read its Cloud spending record, so it refuses Cloud jobs.",
                                fix: "Move \(WiltedCloudSpendLedger.fileName) out of \((owner.directory.path as NSString).abbreviatingWithTildeInPath), then check again. Wilted then counts only spending recorded after that.")
            }
            let worst = WiltedCloudPricing.worstCaseUSD(duration: nil)
            let caps = owner.caps
            let money = WiltedCloudSpendRefusal.money
            // A run outside a window has no window limit; only the 30-day one applies.
            if owner.windowOpening != nil {
                if caps.perWindowUSD + 1e-9 < worst {
                    return .warning(
                        "The window limit \(money(caps.perWindowUSD)) is below the \(money(worst)) a long episode could cost.",
                        fix: "Shorter episodes still fit. Raise the window limit in Settings to allow longer ones.")
                }
                if totals.window + worst > caps.perWindowUSD + 1e-9 {
                    return .failed(
                        "\(money(totals.window)) of this window's \(money(caps.perWindowUSD)) Cloud limit is spent or reserved, so a long episode would be refused.",
                        fix: "Raise the window limit in Settings, or wait for the next window.")
                }
            }
            if totals.rolling + worst > caps.perThirtyDaysUSD + 1e-9 {
                return .warning(
                    "\(money(max(0, caps.perThirtyDaysUSD - totals.rolling))) of the 30-day Cloud limit is left, so a long episode would be refused.",
                    fix: "Wait for earlier spending to age out of the 30 days, then check again.")
            }
            return .ready()
        }

        // MARK: Shared calls

        private func account() async -> Account {
            if let accountTask { return await accountTask.value }
            let task = Task { () -> Account in
                let response = await self.call(["auth", "list", "--filter=status:ACTIVE", "--format=value(account)"])
                if let problem = WiltedCloudTranscriptionChecks.Problem.classify(response) {
                    return .failed(problem == .other || problem == .permission
                        ? .failed("The signed-in Google Cloud account could not be read.", fix: WiltedCloudTranscriptionChecks.loginCommand)
                        : WiltedCloudTranscriptionChecks.outcome(for: problem, subject: "Checking your Google Cloud sign-in"))
                }
                guard case let .finished(_, stdout, _) = response,
                      let first = stdout.split(whereSeparator: \.isNewline).first
                        .map({ $0.trimmingCharacters(in: .whitespaces) }), !first.isEmpty else {
                    return .failed(.failed("No Google account is signed in to gcloud.", fix: WiltedCloudTranscriptionChecks.loginCommand))
                }
                return .signedIn(first)
            }
            accountTask = task
            return await task.value
        }

        private func jobState(_ config: PodcastCloudTranscriptionConfig) async -> Job {
            if let jobTask { return await jobTask.value }
            let task = Task { () -> Job in
                let response = await self.call(
                    ["run", "jobs", "describe", config.job, "--region", config.region, "--format=json"],
                    project: config.project)
                if let problem = WiltedCloudTranscriptionChecks.Problem.classify(response) {
                    return .failed(WiltedCloudTranscriptionChecks.outcome(for: problem, subject: "The Cloud job"))
                }
                guard case let .finished(_, stdout, _) = response else { return .found(imageDigest: nil) }
                return .found(imageDigest: Self.imageDigest(in: stdout))
            }
            jobTask = task
            return await task.value
        }

        /// The `@sha256:` digest of the job's first container image, as the
        /// worker reads it from `gcloud run jobs describe --format=json`.
        static func imageDigest(in json: String) -> String? {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
                  let spec = (object["spec"] as? [String: Any])?["template"] as? [String: Any],
                  let template = (spec["spec"] as? [String: Any])?["template"] as? [String: Any],
                  let containers = (template["spec"] as? [String: Any])?["containers"] as? [[String: Any]],
                  let image = containers.first?["image"] as? String,
                  let at = image.range(of: "@sha256:", options: .backwards) else { return nil }
            let digest = String(image[image.index(after: at.lowerBound)...])
            let hex = digest.dropFirst("sha256:".count)
            let valid = digest.hasPrefix("sha256:") && hex.count == 64
                && hex.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
            return valid ? digest : nil
        }
    }
}
