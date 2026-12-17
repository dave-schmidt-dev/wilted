import Foundation
import Testing
@testable import WiltedProducer

/// The OpenCode command-line sender, driven through fake `/bin/sh` executables.
@Suite("OpenCode CLI labeller sender")
struct OpenCodeCLILabellerSenderTests {
    private static let textLines = """
        {"type":"text","part":{"sessionID":"ses_abc123","text":"{\\"breaks\\":"}}
        not json at all
        {"type":"text","part":{"sessionID":"ses_abc123","text":"[]}"}}
        {"type":"step_finish","part":{"sessionID":"ses_abc123","tokens":{"input":735,"output":15,"reasoning":71,"cache":{"read":0}}}}
        """

    private struct Fixture {
        let directory: URL
        var home: URL { directory.appendingPathComponent("home") }
        var script: URL { directory.appendingPathComponent("fake-opencode") }
        func recorded(_ name: String) -> Data { (try? Data(contentsOf: directory.appendingPathComponent(name))) ?? Data() }
        func recordedText(_ name: String) -> String { String(decoding: recorded(name), as: UTF8.self) }

        /// Writes the fake tool: records its call, prints `body`, exits with `status`.
        init(output: String = "", status: Int = 0, extra: String = "", holdAfterOutput: Bool = false) throws {
            directory = OwnedTestTemp.root.appendingPathComponent("opencode-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try output.write(to: directory.appendingPathComponent("canned.jsonl"), atomically: true, encoding: .utf8)
            let d = directory.path
            let hold = holdAfterOutput
                ? "while [ ! -f '\(d)/release' ]; do sleep 0.02; done"
                : ""
            let source = """
                #!/bin/sh
                if [ "$1" = "session" ]; then echo "$@" >> '\(d)/session-args'; exit 0; fi
                echo ran >> '\(d)/ran'
                for a in "$@"; do echo "$a"; done > '\(d)/args'
                /usr/bin/env > '\(d)/env'
                pwd > '\(d)/cwd'
                \(extra)
                cat > '\(d)/stdin'
                cat '\(d)/canned.jsonl'
                \(hold)
                exit \(status)
                """
            try source.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        }

        func release() {
            try? Data().write(to: directory.appendingPathComponent("release"))
        }

        var sessionArgsURL: URL { directory.appendingPathComponent("session-args") }

        func sender(timeLimit: Duration = .seconds(30)) -> OpenCodeCLILabellerSender {
            OpenCodeCLILabellerSender(
                executableURL: script, homeDirectory: home,
                realHomeDirectory: directory.appendingPathComponent("realhome"), timeLimit: timeLimit,
                sessionDeleteLimit: .seconds(5))
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var seen: [LabellerProgress] = []
        var started: Int { lock.withLock { count } }
        var progress: [LabellerProgress] { lock.withLock { seen } }
        func start() { lock.withLock { count += 1 } }
        func report(_ item: LabellerProgress) { lock.withLock { seen.append(item) } }
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&self.value) } }
        var current: Value { lock.withLock { value } }
    }

    private func run(_ sender: OpenCodeCLILabellerSender, prompt: String = "hello", model: String = "deepseek-v4.1-flash",
                     level: String = "low", counter: Counter = Counter(),
                     observer: LabellerRequestObserver? = nil) async throws -> LabellerResponse {
        var request = LabellerRequest(prompt: prompt, modelID: model, reasoningLevel: level)
        request.observer = observer
        return try await sender.send(
            request,
            onRequestStarted: { counter.start() }, onProgress: { counter.report($0) })
    }

    @Test func successRunsTheToolExactlyAsSpecified() async throws {
        let fixture = try Fixture(output: Self.textLines)
        let prompt = String(repeating: "transcript é ", count: 54_000)
        #expect(prompt.utf8.count > 700_000)
        let counter = Counter()
        let response = try await run(fixture.sender(), prompt: prompt, counter: counter)
        #expect(response.text == #"{"breaks":[]}"#)
        #expect(response.usage == LabellerUsage(promptTokens: 735, completionTokens: 15, reasoningTokens: 71))
        #expect(response.requestCount == 1)
        #expect(counter.started == 1)
        #expect(counter.progress.last?.failure == nil)
        #expect(fixture.recordedText("args").split(separator: "\n").map(String.init) == [
            "run", "--standalone", "--title", "wilted-labeller", "--agent", "labeller",
            "--model", "opencode-go/deepseek-v4.1-flash#low", "--format", "json"])
        #expect(fixture.recorded("stdin") == Data(prompt.utf8))
        let expectedWork = fixture.home.appendingPathComponent("work").path
        let recordedWork = fixture.recordedText("cwd").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(recordedWork == expectedWork || recordedWork == "/private" + expectedWork)
        let ignored: Set<String> = ["PWD", "SHLVL", "_", "OLDPWD", "__CF_USER_TEXT_ENCODING"]
        var environment: [String: String] = [:]
        for line in fixture.recordedText("env").split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let name = String(line[..<equals])
            if !ignored.contains(name) { environment[name] = String(line[line.index(after: equals)...]) }
        }
        let real = fixture.directory.appendingPathComponent("realhome")
        #expect(environment == [
            "HOME": fixture.home.path, "PATH": "/usr/bin:/bin",
            "XDG_CONFIG_HOME": fixture.home.path + "/config",
            "XDG_DATA_HOME": real.path + "/.local/share", "XDG_CACHE_HOME": real.path + "/.cache",
            "XDG_STATE_HOME": real.path + "/.local/state"])
        let config = try String(contentsOf: fixture.home.appendingPathComponent("work/opencode.jsonc"), encoding: .utf8)
        #expect(config == OpenCodeCLILabellerSender.agentConfiguration)
        #expect(fixture.recordedText("session-args").trimmingCharacters(in: .whitespacesAndNewlines)
            == "session delete ses_abc123")
    }

    @Test func observerSeesLiveStdoutBeforeExitAndOutcomeBeforeCleanup() async throws {
        let fixture = try Fixture(output: Self.textLines, holdAfterOutput: true)
        let outputs = LockedBox<[Int]>([])
        let outcomes = LockedBox<[OpenCodeChildOutcome]>([])
        let order = LockedBox<[String]>([])
        let released = LockedBox(false)
        let outputBeforeRelease = LockedBox<[Bool]>([])
        let sessionAtOutcome = LockedBox<[Bool]>([])
        let sessionURL = fixture.sessionArgsURL
        let observer = LabellerRequestObserver(
            onOutputBytes: { bytes in
                outputBeforeRelease.withLock { $0.append(!released.current) }
                order.withLock { $0.append("output") }
                // Publish only after all callback assertions have been recorded.
                outputs.withLock { $0.append(bytes) }
            },
            onProcessOutcome: { outcome in
                outcomes.withLock { $0.append(outcome) }
                order.withLock { $0.append("outcome") }
                sessionAtOutcome.withLock { $0.append(FileManager.default.fileExists(atPath: sessionURL.path)) }
            })
        let counter = Counter()
        let sender = fixture.sender(timeLimit: .seconds(10))
        let task = Task { try await run(sender, counter: counter, observer: observer) }
        let deadline = ContinuousClock.now + .seconds(5)
        while outputs.current.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!outputs.current.isEmpty, "output is observed while the child is still running")
        #expect(outcomes.current.isEmpty, "the child has not exited while held")
        released.withLock { $0 = true }
        fixture.release()
        let response = try await task.value
        #expect(response.text == #"{"breaks":[]}"#)
        let expectedBytes = Data(Self.textLines.utf8).count
        #expect(outputs.current.last == expectedBytes)
        #expect(outputs.current.allSatisfy { $0 > 0 && $0 <= expectedBytes })
        #expect(outcomes.current == [.exited(0)])
        #expect(order.current.last == "outcome")
        #expect(order.current.filter { $0 == "output" }.count == outputs.current.count)
        #expect(outputBeforeRelease.current.allSatisfy { $0 })
        #expect(sessionAtOutcome.current == [false])
        #expect(fixture.recordedText("session-args").contains("session delete ses_abc123"))
        #expect(counter.progress.count == 1)
        #expect(counter.progress.last?.bytesReceived == expectedBytes)
    }

    @Test func observerReportsNonzeroExitBeforeTypedErrorWithoutDisclosingMessage() async throws {
        let line = #"{"type":"error","error":{"type":"auth.failed","message":"SECRET provider text"}}"#
        let fixture = try Fixture(output: line, status: 1)
        let outputs = LockedBox<[Int]>([])
        let outcomes = LockedBox<[OpenCodeChildOutcome]>([])
        let observer = LabellerRequestObserver(
            onOutputBytes: { bytes in outputs.withLock { $0.append(bytes) } },
            onProcessOutcome: { outcome in outcomes.withLock { $0.append(outcome) } })
        let counter = Counter()
        var thrown: (any Error)?
        do { _ = try await run(fixture.sender(), counter: counter, observer: observer) } catch { thrown = error }
        #expect(thrown as? LabellerFailure == .keyRejected)
        #expect(outcomes.current == [.exited(1)])
        #expect(outputs.current.last == Data(line.utf8).count)
        #expect(counter.progress.last?.failure?.errorType == "auth.failed")
        #expect(!String(describing: thrown as Any).contains("SECRET"))
        #expect(!String(describing: counter.progress).contains("SECRET"))
    }

    @Test func observerReportsSilenceAsZeroOutputWithZeroExit() async throws {
        let fixture = try Fixture(output: "", status: 0)
        let outputs = LockedBox<[Int]>([])
        let outcomes = LockedBox<[OpenCodeChildOutcome]>([])
        let observer = LabellerRequestObserver(
            onOutputBytes: { bytes in outputs.withLock { $0.append(bytes) } },
            onProcessOutcome: { outcome in outcomes.withLock { $0.append(outcome) } })
        await #expect(throws: LabellerFailure.unusableAnswer) {
            try await run(fixture.sender(), observer: observer)
        }
        #expect(outputs.current.isEmpty)
        #expect(outcomes.current == [.exited(0)])
    }

    @Test func silentMonitoredChildAtCutoffHasKnownZeroAndNoOutputTimes() async throws {
        let fixture = try Fixture(output: "", status: 0, holdAfterOutput: true)
        defer { fixture.release() }
        let diagnostics = TranscriptCorrectionDiagnostics()
        let monitoringStarts = LockedBox(0)
        var request = LabellerRequest(prompt: "hello", modelID: "deepseek-v4.1-flash", reasoningLevel: "low")
        request.observer = LabellerRequestObserver(
            onOutputBytes: { diagnostics.recordOutput(index: 0, bytes: $0) },
            onProcessOutcome: { diagnostics.recordProcessOutcome(index: 0, outcome: $0) },
            onMonitoringStarted: {
                diagnostics.recordMonitoringStarted(index: 0)
                monitoringStarts.withLock { $0 += 1 }
            })
        let task = Task {
            try await fixture.sender(timeLimit: .seconds(10)).send(
                request,
                onRequestStarted: { _ = diagnostics.markStarted(index: 0) },
                onProgress: { diagnostics.recordProgress(index: 0, bytes: $0.bytesReceived) })
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while fixture.recorded("ran").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!fixture.recorded("ran").isEmpty, "the silent fake child is running at cutoff")
        #expect(monitoringStarts.current == 1)
        let frozen = diagnostics.freeze()
        let requestFields = try #require(frozen.requestFields["request1"])
        #expect(requestFields.contains("outcome=pending"))
        #expect(requestFields.contains("bytes=0"))
        #expect(requestFields.contains("first=unknown"))
        #expect(requestFields.contains("last=unknown"))
        #expect(requestFields.contains("transport=unknown"))

        fixture.release()
        await #expect(throws: LabellerFailure.unusableAnswer) { try await task.value }
        #expect(diagnostics.freeze() == frozen)
    }

    @Test func observerReportsInvalidReplyTextOutputWithZeroExit() async throws {
        let line = #"{"type":"text","part":{"sessionID":"ses_q1","text":"not a correction"}}"#
        let fixture = try Fixture(output: line)
        let outputs = LockedBox<[Int]>([])
        let outcomes = LockedBox<[OpenCodeChildOutcome]>([])
        let observer = LabellerRequestObserver(
            onOutputBytes: { bytes in outputs.withLock { $0.append(bytes) } },
            onProcessOutcome: { outcome in outcomes.withLock { $0.append(outcome) } })
        let response = try await run(fixture.sender(), observer: observer)
        #expect(response.text == "not a correction")
        #expect(outputs.current.last == Data(line.utf8).count)
        #expect(outcomes.current == [.exited(0)])
    }

    @Test func errorEventMapsToModelUnavailableWithoutKeepingTheMessage() async throws {
        let line = #"{"type":"error","error":{"type":"provider.no-route","message":"Model unavailable: secret"}}"#
        let fixture = try Fixture(output: line, status: 1)
        let counter = Counter()
        var thrown: (any Error)?
        do { _ = try await run(fixture.sender(), counter: counter) } catch { thrown = error }
        #expect(thrown as? LabellerFailure == .modelUnavailable)
        #expect(counter.progress.first?.failure == LabellerFailureDetail(status: 0, errorType: "provider.no-route"))
        #expect(!String(describing: thrown as Any).contains("secret"))
        #expect(!String(describing: counter.progress).contains("secret"))
    }

    @Test(arguments: [
        ("provider.no-route", LabellerFailure.modelUnavailable), ("some.model-gone", .modelUnavailable),
        ("auth.failed", .keyRejected), ("bad.credentials", .keyRejected), ("permission.denied", .keyRejected),
        ("rate.exceeded", .rateLimited(retryAfter: nil)), ("quota.hit", .usageLimit), ("usage.cap", .usageLimit),
        ("billing.due", .usageLimit), ("usage_limit_exceeded", .usageLimit),
        ("rate_limit_error", .rateLimited(retryAfter: nil)), ("authentication_error", .keyRejected),
        ("time.limit", .temporary), ("text.generate", .temporary), ("boom", .temporary)])
    func errorTypesMapInOrder(type: String, expected: LabellerFailure) {
        let line = #"{"type":"error","error":{"type":"\#(type)","message":"x"}}"#
        let parsed = OpenCodeCLILabellerSender.parse(output: Data(line.utf8))
        #expect(parsed.hasError)
        #expect(OpenCodeCLILabellerSender.failure(forErrorType: parsed.errorType) == expected)
        #expect(OpenCodeCLILabellerSender.failure(forErrorType: nil) == .temporary)
    }

    @Test func parserUsesTheLastStepFinishAndFirstSessionAndCleansTheType() {
        let output = """
            {"type":"step_finish","sessionID":"bad id","part":{"tokens":{"input":1,"output":2,"reasoning":3}}}
            {"type":"step_finish","part":{"sessionID":"ses_Z9","tokens":{"input":10,"output":20,"reasoning":30}}}
            {"type":"error","error":{"type":"A b;c/d.e"}}
            """
        let parsed = OpenCodeCLILabellerSender.parse(output: Data(output.utf8))
        #expect(parsed.usage == LabellerUsage(promptTokens: 10, completionTokens: 20, reasoningTokens: 30))
        #expect(parsed.sessionID == "ses_Z9")
        #expect(parsed.errorType == "Abcd.e")
    }

    @Test func nonZeroExitWithNoOutputIsTemporary() async throws {
        let fixture = try Fixture(status: 1)
        await #expect(throws: LabellerFailure.temporary) { try await run(fixture.sender()) }
    }

    @Test func whitespaceOnlyAnswerIsUnusable() async throws {
        let fixture = try Fixture(output: #"{"type":"text","part":{"sessionID":"ses_q1","text":"  \n "}}"#)
        await #expect(throws: LabellerFailure.unusableAnswer) { try await run(fixture.sender()) }
    }

    @Test(arguments: ["bad model", "a;b", ""])
    func unsafeModelIDIsRefusedWithoutRunning(model: String) async throws {
        let fixture = try Fixture(output: Self.textLines)
        let counter = Counter()
        await #expect(throws: LabellerFailure.modelUnavailable) { try await run(fixture.sender(), model: model, counter: counter) }
        await #expect(throws: LabellerFailure.modelUnavailable) { try await run(fixture.sender(), level: "lo w", counter: counter) }
        #expect(counter.started == 0)
        #expect(fixture.recorded("ran").isEmpty)
    }

    @Test func missingExecutableIsTemporaryAfterTheStartCallback() async throws {
        let directory = OwnedTestTemp.root.appendingPathComponent("opencode-\(UUID().uuidString)")
        let sender = OpenCodeCLILabellerSender(
            executableURL: directory.appendingPathComponent("nope"), homeDirectory: directory.appendingPathComponent("home"),
            realHomeDirectory: directory)
        let counter = Counter()
        let outcomes = LockedBox<[OpenCodeChildOutcome]>([])
        let observer = LabellerRequestObserver(
            onOutputBytes: { _ in },
            onProcessOutcome: { outcome in outcomes.withLock { $0.append(outcome) } })
        await #expect(throws: LabellerFailure.temporary) {
            try await run(sender, counter: counter, observer: observer)
        }
        #expect(counter.started == 1)
        #expect(outcomes.current == [.launchFailed])
        #expect(!OpenCodeCLILabellerSender.isAvailable(executableURL: directory.appendingPathComponent("nope")))
    }

    @Test func timeLimitKillsTheChildPromptly() async throws {
        let fixture = try Fixture(extra: "sleep 60")
        let started = ContinuousClock.now
        let outcomes = LockedBox<[OpenCodeChildOutcome]>([])
        let observer = LabellerRequestObserver(
            onOutputBytes: { _ in },
            onProcessOutcome: { outcome in outcomes.withLock { $0.append(outcome) } })
        await #expect(throws: LabellerFailure.temporary) {
            try await run(fixture.sender(timeLimit: .milliseconds(50)), observer: observer)
        }
        #expect(outcomes.current == [.timedOut])
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func cancellationKillsTheChildPromptly() async throws {
        let fixture = try Fixture(extra: "sleep 60")
        let sender = fixture.sender()
        let started = ContinuousClock.now
        let outcomes = LockedBox<[OpenCodeChildOutcome]>([])
        let observer = LabellerRequestObserver(
            onOutputBytes: { _ in },
            onProcessOutcome: { outcome in outcomes.withLock { $0.append(outcome) } })
        let task = Task { try await run(sender, observer: observer) }
        // Cancel once the fake tool has really started (it records `ran` first), not after a fixed wait.
        let deadline = ContinuousClock.now + .seconds(10)
        while fixture.recorded("ran").isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!fixture.recorded("ran").isEmpty, "the child started before the cancel")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(outcomes.current == [.cancelled])
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func preferenceDefaultsOffAndRoundTrips() throws {
        let suite = "wilted-opencode-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AdLabellerPreferences(preferences: defaults)
        #expect(preferences.usesOpenCodeCLI == false)
        preferences.usesOpenCodeCLI = true
        #expect(preferences.usesOpenCodeCLI)
        #expect(defaults.bool(forKey: "wilted.adLabeller.useOpenCodeCLI"))
        preferences.usesOpenCodeCLI = false
        #expect(preferences.usesOpenCodeCLI == false)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["WILTED_LIVE_OPENCODE_CLI"] == "1"))
    func liveRun() async throws {
        let home = OwnedTestTemp.root.appendingPathComponent("live-\(UUID().uuidString)")
        let sender = OpenCodeCLILabellerSender(homeDirectory: home)
        let prompt = #"Transcript cues: [0] 0.0-5.0 welcome. [1] 5.0-35.0 this episode is sponsored by Example Mattress, use code SHOW. [2] 35.0-60.0 back to the guest. Reply with only {"breaks":[{"start":seconds,"end":seconds}]}."#
        let response = try await run(sender, prompt: prompt)
        #expect(response.text.contains("\"breaks\""))
    }
}
