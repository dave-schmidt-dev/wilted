import CryptoKit
import Darwin
import Foundation
import os
import OSLog
import WiltedDomain

/// Runs the pipeline worker as a subprocess.
///
/// The worker is Python because the ad detection it wraps is Python: about
/// 1,500 lines of tuned prompts and boundary verification that would lose its
/// tuning in translation. Paths remain configurable for tests and local
/// recovery, while production defaults stay inside this project.
public struct SubprocessPodcastPipelineRunner: PodcastPipelineRunning, Sendable {
    public struct Configuration: Sendable {
        public var interpreterURL: URL
        public var workerURL: URL
        public var pythonPath: URL?
        public var timeout: TimeInterval
        /// How long a worker may take to exit after SIGTERM before it is killed.
        public var terminationGrace: TimeInterval
        /// Directories appended to the worker's PATH when absent. The cut
        /// shells out to ffmpeg, and an app launched from Finder inherits a
        /// PATH that has never heard of Homebrew.
        public var toolSearchPaths: [String]
        /// Directories placed ahead of the inherited PATH, e.g. bundled Helpers.
        public var preferredToolSearchPaths: [String]
        /// How hard the worker may compete with the rest of the Mac. Read at each launch, so the
        /// Settings switch applies to the next preparation without a relaunch.
        public var priority: WorkerPriority
        /// Lowers a launched worker's priority; tests record the call instead.
        var lowerPriority: @Sendable (pid_t, Int32) -> Void = { pid, nice in
            _ = setpriority(PRIO_PROCESS, id_t(pid), nice)
        }

        public static let defaultToolSearchPaths = ["/opt/homebrew/bin", "/usr/local/bin"]

        public init(
            interpreterURL: URL,
            workerURL: URL,
            pythonPath: URL? = nil,
            timeout: TimeInterval = 7_200,
            toolSearchPaths: [String] = Configuration.defaultToolSearchPaths,
            priority: WorkerPriority = .userSetting,
            preferredToolSearchPaths: [String] = [],
            terminationGrace: TimeInterval = 5
        ) {
            self.interpreterURL = interpreterURL
            self.workerURL = workerURL
            self.pythonPath = pythonPath
            self.timeout = timeout
            self.terminationGrace = terminationGrace
            self.toolSearchPaths = toolSearchPaths
            self.priority = priority
            self.preferredToolSearchPaths = preferredToolSearchPaths
        }

        /// The PATH the worker runs with: any preferred directories, then the
        /// inherited one, then any search path it does not already contain, in order.
        /// Every named entry is kept; empty entries, which POSIX reads as the current
        /// directory, are dropped on purpose for a process that shells out to ffmpeg.
        /// Nothing at all falls back to the system default rather than an empty string,
        /// which Python's `shutil.which` treats as no PATH.
        public func workerPATH(inherited: String?) -> String {
            let entries = MediaToolResolver.order(
                preferred: preferredToolSearchPaths, inherited: inherited, trailing: toolSearchPaths)
            if entries.isEmpty { return "/usr/bin:/bin:/usr/sbin:/sbin" }
            return entries.joined(separator: ":")
        }

        /// Where the pieces live on this machine, overridable per environment.
        ///
        /// A three-hour episode can spend an hour in speech-to-text and ad
        /// classification, so the default timeout is generous by design: a
        /// tighter one would abandon real work rather than catch a hang.
        public static func resolved(
            environment: [String: String] = ProcessInfo.processInfo.environment,
            bundleURL: URL? = Bundle.main.bundleURL
        ) -> Configuration {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let runtime = home.appending(path: "Developer/Projects/wilted/Producer/Runtime")
            let interpreter = environment["WILTED_PIPELINE_PYTHON"].map { URL(fileURLWithPath: $0) }
                ?? runtime.appending(path: ".venv/bin/python")
            let sources = PodcastPipelineSourceResolver.resolve(
                resourcesURL: Bundle.main.resourceURL,
                homeDirectoryURL: home,
                workerOverride: environment["WILTED_PIPELINE_WORKER"].map { URL(fileURLWithPath: $0) },
                sourceRootOverride: environment["WILTED_PIPELINE_PYTHONPATH"].map { URL(fileURLWithPath: $0) }
            )
            let timeout = environment["WILTED_PIPELINE_TIMEOUT_S"].flatMap(TimeInterval.init) ?? 7_200
            let resolver = MediaToolResolver(bundleURL: bundleURL, environment: environment)
            return Configuration(interpreterURL: interpreter, workerURL: sources.workerURL,
                                 pythonPath: sources.sourceRootURL, timeout: timeout,
                                 toolSearchPaths: resolver.trailingToolDirectories,
                                 preferredToolSearchPaths: resolver.bundledToolDirectory.map { [$0.path] } ?? [])
        }
    }

    public let configuration: Configuration

    private let retrySleep: @Sendable (Duration) async throws -> Void

    public init(configuration: Configuration = .resolved(),
                retrySleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.retrySleep = retrySleep
        self.configuration = configuration
    }

    /// The revision of the worker and runtime source this runner executes.
    public func codeRevision() async -> String? {
        switch PodcastPipelineSourceResolver.bundleState(
            workerURL: configuration.workerURL,
            sourceRootURL: configuration.pythonPath,
            resourcesURL: Bundle.main.resourceURL
        ) {
        case .bothBundled:
            return PodcastPreparationBuildStamp.installedSourceCommit()
        case .mixed:
            return nil
        case .neitherBundled:
            break
        }
        let directories = [configuration.workerURL.deletingLastPathComponent()] + [configuration.pythonPath].compactMap { $0 }
        return await PodcastPreparationBuildStamp.checkoutRevision(of: directories)
    }

    public func run(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        var attempt = 1
        var everyLaunchWasInterruptedAtStartup = true
        while true {
            guard !Task.isCancelled else { throw PodcastPreparationError.cancelled }
            do {
                return try await runOnce(request: request, onProgress: onProgress)
            } catch let crash as StartupExit {
                guard !Task.isCancelled else { throw PodcastPreparationError.cancelled }
                everyLaunchWasInterruptedAtStartup = everyLaunchWasInterruptedAtStartup
                    && crash.failure == .workerStartupInterrupted
                guard attempt < 3 else {
                    if crash.failure == .workerStartupInterrupted && !everyLaunchWasInterruptedAtStartup {
                        throw PodcastPreparationError.workerFailed(
                            code: "no-output", message: "the worker exited without a result during startup retries")
                    }
                    throw crash.failure
                }
                let delay = Duration.seconds(2 * attempt)
                Self.logger.warning("Worker exited before reporting progress on attempt \(attempt); retrying")
                do {
                    try await retrySleep(delay)
                    try Task.checkCancellation()
                } catch is CancellationError {
                    throw PodcastPreparationError.cancelled
                }
                attempt += 1
            }
        }
    }

    private struct StartupExit: Error {
        let failure: PodcastPreparationError
    }

    private func runOnce(
        request: Data,
        onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        let fileManager = FileManager.default
        guard fileManager.isExecutableFile(atPath: configuration.interpreterURL.path) else {
            throw PodcastPreparationError.workerUnavailable(
                "no interpreter at \(configuration.interpreterURL.path); run "
                + "`uv sync --project Producer/Runtime --locked` from ~/Developer/Projects/wilted "
                + "or set WILTED_PIPELINE_PYTHON"
            )
        }
        guard fileManager.fileExists(atPath: configuration.workerURL.path) else {
            throw PodcastPreparationError.workerUnavailable("no worker at \(configuration.workerURL.path)")
        }
        if let pythonPath = configuration.pythonPath {
            let requiredRuntimeSource = pythonPath.appending(path: "wilted/execution_capability.py")
            guard fileManager.fileExists(atPath: requiredRuntimeSource.path) else {
                throw PodcastPreparationError.workerUnavailable(
                    "no Wilted runtime source at \(requiredRuntimeSource.path); "
                    + "restore Producer/Runtime/src from the repository or set WILTED_PIPELINE_PYTHONPATH"
                )
            }
        }
        let cloudMode = Self.isCloudRequest(request)
        let startedAt = Date()
        let process = Process()
        process.executableURL = configuration.interpreterURL
        process.arguments = [configuration.workerURL.path]
        var environment = ProcessInfo.processInfo.environment
        if let pythonPath = configuration.pythonPath { environment["PYTHONPATH"] = pythonPath.path }
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        // The worker bounds its own waits and retries to the same timeout this
        // runner enforces, so the value it reads must match the configured one.
        environment["WILTED_PIPELINE_TIMEOUT_S"] = String(configuration.timeout)
        environment["PATH"] = configuration.workerPATH(inherited: environment["PATH"])
        process.environment = environment
        let lowPriority = configuration.priority.isLow()
        if lowPriority { process.qualityOfService = .utility }
        let exitObservation = ProcessExitObservation()
        process.terminationHandler = { child in
            exitObservation.record(terminationStatus: child.terminationStatus)
        }

        let input = Pipe(), output = Pipe(), errors = Pipe()
        // A worker that dies before reading its request leaves the write end
        // broken, and the default disposition for SIGPIPE would take this
        // process down with it. The write must fail as an error instead.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let collector = WorkerOutputCollector(onProgress: onProgress)
        errors.fileHandleForReading.readabilityHandler = { collector.read($0, progress: true) }
        output.fileHandleForReading.readabilityHandler = { collector.read($0, progress: false) }
        defer {
            errors.fileHandleForReading.readabilityHandler = nil
            output.fileHandleForReading.readabilityHandler = nil
            collector.stopReading()
            // Stop/read synchronization prevents queued handlers touching a
            // closed descriptor, including failed launches and cancellation.
            for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                           output.fileHandleForReading, output.fileHandleForWriting,
                           errors.fileHandleForReading, errors.fileHandleForWriting] {
                try? handle.close()
            }
        }
        do { try process.run() } catch {
            Self.logSummary(.launchFailed, request, nil, startedAt)
            throw PodcastPreparationError.workerUnavailable(String(describing: error))
        }
        let lease: BackgroundWorkerLease.Token?
        do {
            lease = try BackgroundWorkerLease.publish(for: process)
        } catch {
            try await terminateAndReap(process, exitObservation: exitObservation)
            Self.logSummary(.launchFailed, request, nil, startedAt)
            throw PodcastPreparationError.workerFailed(
                code: "worker-lease",
                message: "could not confirm a private worker lifetime lease before sending the request"
            )
        }
        defer { BackgroundWorkerLease.finish(lease) }
        // Before the worker has started its own tools: speech-to-text, ffmpeg and the labeller all
        // inherit this, while playback and the app itself stay at normal priority.
        if lowPriority { configuration.lowerPriority(process.processIdentifier, WorkerPriority.lowNiceValue) }
        // The child owns its duplicated stdin reader now. Keeping this parent's
        // reader open would let a blocked writer wait forever after child exit.
        try? input.fileHandleForReading.close()
        // Off the calling task on purpose. A request carrying a published
        // transcript is larger than a pipe buffer, so a synchronous write
        // blocks until the worker drains it -- and a worker that dies first
        // would deadlock the caller before the timeout loop below ever starts.
        // A broken pipe is not reported here; the missing result is.
        let writer = Task.detached {
            let handle = input.fileHandleForWriting
            try? handle.write(contentsOf: request)
            try? handle.close()
        }
        defer { writer.cancel() }

        let processID = process.processIdentifier
        let deadline = Date().addingTimeInterval(configuration.timeout)
        var interrupted: PodcastPreparationError?
        while exitObservation.terminationStatus == nil {
            if Task.isCancelled {
                interrupted = .cancelled
                break
            }
            if Date() >= deadline {
                interrupted = .workerTimedOut
                break
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if let interrupted {
            // Quit on a Cloud worker kills its whole process group at once, so
            // its gcloud children die with it and Quit never waits on the cloud;
            // the next launch cancels the execution (WiltedCloudReconciler). A
            // plain Cancel or a timeout keeps the SIGTERM grace, so the worker
            // cancels its execution and deletes its objects itself.
            try await terminateAndReap(
                process, exitObservation: exitObservation,
                immediateKill: cloudMode && interrupted == .cancelled && Self.isAppTerminating)
            await writer.value
            errors.fileHandleForReading.readabilityHandler = nil
            output.fileHandleForReading.readabilityHandler = nil
            collector.stopReading()
            // No drain here: a grandchild that outlived the worker can hold
            // stderr open, and waiting for its EOF would hang the timeout.
            collector.flushProgress()
            if !Self.isInterpreterStartupInterruption(collector.diagnosticLines()) {
                Self.logDiagnosticTail(collector.diagnosticTail())
            }
            Self.logSummary(interrupted == .workerTimedOut ? .timedOut : .interrupted, request, nil, startedAt)
            throw interrupted
        }
        guard let terminationStatus = exitObservation.terminationStatus else {
            Self.logSummary(.workerError, request, nil, startedAt)
            throw PodcastPreparationError.workerFailed(
                code: "worker-cleanup", message: "owned worker exit was not observed"
            )
        }
        let wasReaped = await Task.detached {
            Self.waitForReapedProcess(processID, until: Date().addingTimeInterval(1))
        }.value
        guard wasReaped else {
            Self.logSummary(.workerError, request, exitObservation.terminationStatus, startedAt)
            throw PodcastPreparationError.workerFailed(
                code: "worker-cleanup", message: "owned worker exited but was not reaped"
            )
        }
        await writer.value
        errors.fileHandleForReading.readabilityHandler = nil
        output.fileHandleForReading.readabilityHandler = nil
        collector.stopReading()
        // The handlers stop firing at exit with bytes possibly still buffered
        // in the pipe, so the tail is drained explicitly. Without this a fast
        // worker's entire result can be lost.
        collector.appendResult(output.fileHandleForReading.readDataToEndOfFile())
        collector.appendProgress(errors.fileHandleForReading.readDataToEndOfFile())
        collector.flushProgress()
        let result = collector.result()
        guard !result.isEmpty else {
            Self.logSummary(.noOutput, request, terminationStatus, startedAt)
            if Self.isInterpreterStartupInterruption(collector.diagnosticLines()) {
                if terminationStatus != 0 && !collector.reportedProgress {
                    Self.logger.warning("Python getpath EINTR before worker progress")
                    throw StartupExit(failure: .workerStartupInterrupted)
                }
                throw PodcastPreparationError.workerFailed(
                    code: "no-output", message: "the worker exited without a result")
            }
            let tail = collector.diagnosticTail()
            Self.logDiagnosticTail(tail)
            let failure = PodcastPreparationError.workerFailed(
                code: "no-output",
                message: "the worker exited with status \(terminationStatus) and produced no result"
            )
            if terminationStatus != 0 && !collector.reportedProgress { throw StartupExit(failure: failure) }
            throw failure
        }
        return result
    }

    /// Matches the consecutive fatal CPython getpath EINTR diagnostic lines.
    /// This assumes stderr comes from the trusted bundled interpreter.
    static func isInterpreterStartupInterruption(_ lines: [String]) -> Bool {
        lines.indices.dropLast(5).contains { index in
            lines[index] == "Exception ignored error evaluating path:"
                && lines[index + 1] == "Traceback (most recent call last):"
                && lines[index + 2].hasPrefix("File \"<frozen getpath>\", line ")
                && lines[index + 2].hasSuffix(", in <module>")
                && lines[index + 3] == "InterruptedError: [Errno 4] Interrupted system call"
                && lines[index + 4] == "Fatal Python error: error evaluating path"
                && lines[index + 5] == "Python runtime state: core initialized"
        }
    }

    /// Observe exit without `Process.waitUntilExit()`, which can wait forever
    /// while polling a run loop that is not being serviced by this async task.
    private func terminateAndReap(
        _ process: Process,
        exitObservation: ProcessExitObservation,
        immediateKill: Bool = false
    ) async throws {
        let grace = immediateKill ? 0 : configuration.terminationGrace
        try await Task.detached {
            let pid = process.processIdentifier
            // Foundation starts each child as its own process group leader, so
            // `signalProcess` reaches the worker's children too.
            if immediateKill {
                if process.isRunning { Self.signalProcess(pid, signal: SIGKILL) }
            } else if process.isRunning {
                Self.signalProcess(pid, signal: SIGTERM)
            }
            let termDeadline = Date().addingTimeInterval(grace)
            while exitObservation.terminationStatus == nil && Date() < termDeadline { usleep(20_000) }
            if process.isRunning && exitObservation.terminationStatus == nil { Self.signalProcess(pid, signal: SIGKILL) }
            let killDeadline = Date().addingTimeInterval(3)
            while exitObservation.terminationStatus == nil && Date() < killDeadline { usleep(20_000) }
            guard exitObservation.terminationStatus != nil,
                  Self.waitForReapedProcess(pid, until: Date().addingTimeInterval(1)) else {
                throw PodcastPreparationError.workerFailed(
                    code: "worker-cleanup", message: "owned worker did not exit after termination escalation"
                )
            }
        }.value
    }

    private static let appTerminating = OSAllocatedUnfairLock(initialState: false)

    /// True while the app is quitting. Only then is a cancelled Cloud worker
    /// killed without grace.
    public static var isAppTerminating: Bool { appTerminating.withLock { $0 } }

    /// The app sets this when Quit starts and clears it if Quit is cancelled.
    public static func setAppTerminating(_ terminating: Bool) {
        appTerminating.withLock { $0 = terminating }
    }

    /// Cloud-mode requests carry the owner's Cloud configuration; Local and
    /// correction requests never do.
    static func isCloudRequest(_ request: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any] else { return false }
        return object["cloudTranscript"] != nil
    }

    private static func signalProcess(_ pid: pid_t, signal: Int32) {
        guard pid > 1 else { return }
        if getpgid(pid) == pid && pid != getpgrp() {
            _ = killpg(pid, signal)
        } else {
            _ = kill(pid, signal)
        }
    }

    /// Foundation owns this child PID; ESRCH confirms its exit has been reaped.
    private static func waitForReapedProcess(_ pid: Int32, until deadline: Date) -> Bool {
        while Date() < deadline {
            let result = kill(pid, 0)
            let error = errno
            if result == -1 && error == ESRCH { return true }
            usleep(20_000)
        }
        let result = kill(pid, 0)
        return result == -1 && errno == ESRCH
    }

    private static let logger = Logger(subsystem: "com.zerodelta.wilted", category: "PreparationWorker")

    private static func logDiagnosticTail(_ tail: String) {
        guard !tail.isEmpty else { return }
        logger.debug("\(tail, privacy: .private)")
    }

    /// Logs the content-free failure summary once, at `.error`, with public fields.
    private static func logSummary(
        _ category: PreparationWorkerFailureSummary.Category,
        _ request: Data, _ status: Int32?, _ startedAt: Date
    ) {
        PreparationWorkerFailureSummary(
            category: category, requestID: PreparationWorkerFailureSummary.requestID(in: request),
            exitStatus: status, elapsedSeconds: Date().timeIntervalSince(startedAt)
        ).log(to: logger)
    }
}

/// Receives Foundation's asynchronous termination observation without making
/// an async caller block on Process.waitUntilExit()'s current run loop.
private final class ProcessExitObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?

    var terminationStatus: Int32? {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    func record(terminationStatus: Int32) {
        lock.lock(); defer { lock.unlock() }
        status = terminationStatus
    }
}

/// Buffers a worker's two output streams from their read handlers.
///
/// The handlers fire on an arbitrary queue, so every access is behind one lock
/// rather than relying on the caller's isolation.
final class WorkerOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let readLock = NSLock()
    private var reading = true
    private var sawProgress = false
    var reportedProgress: Bool { lock.withLock { sawProgress } }

    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var diagnosticBuffer = Data()
    private let onProgress: @Sendable (PodcastPreparationProgress) -> Void

    private static let maxDiagnosticBytes = 8 * 1024
    private static let maxDiagnosticTailCharacters = 600

    init(onProgress: @escaping @Sendable (PodcastPreparationProgress) -> Void = { _ in }) {
        self.onProgress = onProgress
    }

    /// Serialize descriptor reads with shutdown; queued handlers become no-ops.
    func read(_ handle: FileHandle, progress: Bool) {
        readLock.lock(); defer { readLock.unlock() }
        guard reading else { return }
        let data = handle.availableData
        guard !data.isEmpty else {
            handle.readabilityHandler = nil
            return
        }
        if progress { appendProgress(data) } else { appendResult(data) }
    }

    func stopReading() {
        readLock.lock(); defer { readLock.unlock() }
        reading = false
    }

    func appendResult(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock(); stdoutBuffer.append(data); lock.unlock()
    }

    func appendProgress(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        stderrBuffer.append(data)
        var lines: [Data] = []
        while let newline = stderrBuffer.firstIndex(of: 0x0A) {
            lines.append(stderrBuffer[stderrBuffer.startIndex..<newline])
            stderrBuffer = stderrBuffer[stderrBuffer.index(after: newline)...]
        }
        lock.unlock()
        lines.forEach(emit)
    }

    /// A worker that dies mid-line still has something to say, so the partial
    /// tail is offered once at the end rather than discarded.
    func flushProgress() {
        lock.lock()
        let tail = stderrBuffer
        stderrBuffer = Data()
        lock.unlock()
        emit(tail)
    }

    func result() -> Data {
        lock.lock(); defer { lock.unlock() }
        return stdoutBuffer
    }

    func diagnosticLines() -> [String] {
        lock.lock()
        let data = diagnosticBuffer
        lock.unlock()
        let raw = String(decoding: data, as: UTF8.self)
        return raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    func diagnosticTail() -> String {
        let collapsed = diagnosticLines().joined(separator: " | ")
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count > Self.maxDiagnosticTailCharacters {
            return "…" + collapsed.suffix(Self.maxDiagnosticTailCharacters - 1)
        }
        return collapsed
    }

    private func recordDiagnostic(_ line: Data) {
        guard !line.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if !diagnosticBuffer.isEmpty {
            diagnosticBuffer.append(0x0A)
        }
        diagnosticBuffer.append(line)
        trimDiagnosticBuffer()
    }

    private func trimDiagnosticBuffer() {
        guard diagnosticBuffer.count > Self.maxDiagnosticBytes else { return }
        var startIndex = diagnosticBuffer.endIndex - Self.maxDiagnosticBytes
        while startIndex < diagnosticBuffer.endIndex && (diagnosticBuffer[startIndex] & 0xC0) == 0x80 {
            startIndex = diagnosticBuffer.index(after: startIndex)
        }
        diagnosticBuffer = Data(diagnosticBuffer[startIndex...])
    }

    /// An execution name the worker reports: non-empty, short, no control characters.
    private static func boundedExecutionName(_ name: String) -> String? {
        guard !name.isEmpty, name.count <= 256,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }

    private func emit(_ line: Data) {
        guard !line.isEmpty else { return }
        if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
           let stage = object["stage"] as? String {
            lock.withLock { sawProgress = true }
            onProgress(PodcastPreparationProgress(stage: stage,
                                                  detail: object["detail"] as? String ?? "",
                                                  fraction: object["fraction"] as? Double,
                                                  requestID: (object["requestID"] as? String).flatMap(UUID.init(uuidString:)),
                                                  executionName: (object["executionName"] as? String).flatMap(Self.boundedExecutionName)))
            return
        }
        recordDiagnostic(line)
    }
}

/// How the preparation worker shares the Mac. Low runs it, and every tool it starts, at a background
/// priority so a long transcription does not slow what the listener is doing; it still finishes,
/// only yielding when something else wants the processor.
public enum WorkerPriority: Sendable, Equatable {
    case low
    case normal
    /// Follows the Settings switch, which is on until the listener turns it off.
    case userSetting

    /// The `UserDefaults` key behind the Settings switch.
    public static let userSettingKey = "wilted.processing.low-priority"
    /// The nice value a low-priority worker runs at: well below the app, short of the idle-only 20.
    public static let lowNiceValue: Int32 = 10

    public func isLow(defaults: UserDefaults = .standard) -> Bool {
        switch self {
        case .low: true
        case .normal: false
        case .userSetting: defaults.object(forKey: Self.userSettingKey) as? Bool ?? true
        }
    }
}
