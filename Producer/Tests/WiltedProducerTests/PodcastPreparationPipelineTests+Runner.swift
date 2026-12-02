import CryptoKit
import Darwin
import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

extension PodcastPreparationPipelineTests {
    // MARK: Transcript construction

    @Test func recordsAnAbsentTranscriptWhenTheWorkerFoundNoWords() throws {
        let transcript = try PodcastPreparationPipeline.transcript(
            from: Self.payload(text: nil), itemID: Self.itemID, revisionID: Self.revisionID,
            updatedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        )
        #expect(transcript.availability == .absent)
        #expect(transcript.timing == TranscriptTiming.none)
    }

    @Test func recordsOversizedRatherThanDiscardingAnEpisode() throws {
        let huge = String(repeating: "a ", count: Transcript.maximumTextUTF8Bytes)
        let transcript = try PodcastPreparationPipeline.transcript(
            from: Self.payload(text: huge), itemID: Self.itemID, revisionID: Self.revisionID,
            updatedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        )
        #expect(transcript.availability == .oversized)
        #expect(transcript.text == nil)
    }

    /// Timing that will not fit costs the timing, never the words.
    @Test func keepsTheWordsWhenTheCuesExceedTheTransportBudget() throws {
        let cues = try (0..<(Transcript.maximumCueCount + 10)).map {
            try TranscriptCue(startSeconds: Double($0), endSeconds: Double($0) + 1, text: "cue \($0)")
        }
        var payload = Self.payload(text: "Words that fit.")
        payload.timing = .aligned
        payload.cues = cues
        let transcript = try PodcastPreparationPipeline.transcript(
            from: payload, itemID: Self.itemID, revisionID: Self.revisionID,
            updatedAt: Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        )
        #expect(transcript.availability == .available)
        #expect(transcript.text == "Words that fit.")
        #expect(transcript.timing == TranscriptTiming.none)
        #expect(transcript.cues == nil)
    }

    // MARK: Subprocess runner

    /// Exercises the real process plumbing with a shell script standing in for
    /// the Python worker, so stdin delivery, NDJSON progress, and result
    /// collection are covered by the gate without a virtualenv or a model.
    @Test func subprocessRunnerStreamsProgressAndReturnsTheResult() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("worker.sh")
        try """
        #!/bin/sh
        printf '{"stage":"one","detail":"first","fraction":0.25}\\n' >&2
        printf 'not json at all\\n' >&2
        printf '{"stage":"two","detail":"second"}\\n' >&2
        request=$(cat)
        printf '{"ok":true,"echo":%s}' "$request"
        """.write(to: worker, atomically: true, encoding: .utf8)

        let package = directory.appendingPathComponent("wilted")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try Data().write(to: package.appendingPathComponent("execution_capability.py"))
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, pythonPath: directory, timeout: 30
        ))
        let statuses = StatusLog()
        let output = try await runner.run(request: Data(#"{"audioPath":"/tmp/a.mp3"}"#.utf8)) { progress in
            statuses.append(progress.stage, detail: progress.detail, fraction: progress.fraction)
        }

        let decoded = try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        #expect(decoded["ok"] as? Bool == true)
        #expect((decoded["echo"] as? [String: Any])?["audioPath"] as? String == "/tmp/a.mp3")
        #expect(statuses.stages == ["one", "two"])
        #expect(statuses.fractions.first == 0.25)
    }

    @Test func subprocessRunnerReportsAWorkerThatProducesNothing() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("silent.sh")
        try "#!/bin/sh\nexit 3\n".write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: 30
        ), retrySleep: { _ in })
        await #expect(throws: PodcastPreparationError.self) {
            _ = try await runner.run(request: Data("{}".utf8)) { _ in }
        }
    }

    @Test func subprocessRunnerRefusesToStartWithoutItsPieces() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: directory.appendingPathComponent("no-python").path),
            workerURL: directory.appendingPathComponent("worker.py")
        ))
        await #expect(throws: PodcastPreparationError.self) {
            _ = try await missing.run(request: Data("{}".utf8)) { _ in }
        }
    }

    /// Every path is overridable, and the shipped defaults name real things.
    @Test func configurationResolvesFromTheEnvironment() {
        let overridden = SubprocessPodcastPipelineRunner.Configuration.resolved(environment: [
            "WILTED_PIPELINE_PYTHON": "/opt/py", "WILTED_PIPELINE_WORKER": "/opt/w.py",
            "WILTED_PIPELINE_PYTHONPATH": "/opt/src", "WILTED_PIPELINE_TIMEOUT_S": "60",
            "WILTED_PIPELINE_TOOL_PATH": "/opt/tools/bin:/opt/more",
        ])
        #expect(overridden.interpreterURL.path == "/opt/py")
        #expect(overridden.workerURL.path == "/opt/w.py")
        #expect(overridden.pythonPath?.path == "/opt/src")
        #expect(overridden.timeout == 60)
        #expect(overridden.toolSearchPaths == ["/opt/tools/bin", "/opt/more"])

        let defaults = SubprocessPodcastPipelineRunner.Configuration.resolved(environment: [:])
        let activeRuntime = "/Documents/Projects/wilted/Producer/Runtime"
        #expect(defaults.interpreterURL.path.hasSuffix(activeRuntime + "/.venv/bin/python"))
        #expect(defaults.pythonPath?.path.hasSuffix(activeRuntime + "/src") == true)
        #expect(defaults.workerURL.lastPathComponent == "wilted_pipeline.py")
        #expect(!defaults.interpreterURL.path.contains("wilted-old"))
        #expect(defaults.pythonPath?.path.contains("wilted-old") == false)
        #expect(defaults.timeout > 0)
        #expect(defaults.toolSearchPaths.contains("/opt/homebrew/bin"))
    }

    @Test func pipelineSourcesPreferTheBundleAndFallbackOnlyWhenItsDirectoryIsAbsent() throws {
        let root = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "Resources", directoryHint: .isDirectory)
        let package = resources.appending(path: "WiltedWorker", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)

        let bundled = PodcastPipelineSourceResolver.resolve(
            resourcesURL: resources,
            homeDirectoryURL: root
        )
        #expect(bundled.workerURL == package.appending(path: "Workers/wilted_pipeline.py"))
        #expect(bundled.sourceRootURL == package.appending(path: "src", directoryHint: .isDirectory))
        #expect(PodcastPipelineSourceResolver.bundleState(
            workerURL: bundled.workerURL, sourceRootURL: bundled.sourceRootURL, resourcesURL: resources
        ) == .bothBundled)

        // The directory exists but is incomplete, so it must not silently mix in checkout files.
        #expect(!FileManager.default.fileExists(atPath: bundled.workerURL.path))
        #expect(!FileManager.default.fileExists(atPath: bundled.sourceRootURL.path))

        try FileManager.default.removeItem(at: package)
        let checkout = PodcastPipelineSourceResolver.resolve(
            resourcesURL: resources,
            homeDirectoryURL: root
        )
        #expect(checkout.workerURL == root.appending(path: "Documents/Projects/wilted/Producer/Workers/wilted_pipeline.py"))
        #expect(checkout.sourceRootURL == root.appending(
            path: "Documents/Projects/wilted/Producer/Runtime/src", directoryHint: .isDirectory
        ))
        #expect(PodcastPipelineSourceResolver.bundleState(
            workerURL: checkout.workerURL, sourceRootURL: checkout.sourceRootURL, resourcesURL: resources
        ) == .neitherBundled)
    }

    @Test func pipelineWorkerAndSourcesCanBeOverriddenIndependently() throws {
        let root = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: resources.appending(path: "WiltedWorker", directoryHint: .isDirectory),
            withIntermediateDirectories: true
        )
        let customWorker = root.appending(path: "custom/worker.py")
        let customSources = root.appending(path: "custom/src", directoryHint: .isDirectory)

        let workerOverride = PodcastPipelineSourceResolver.resolve(
            resourcesURL: resources,
            homeDirectoryURL: root,
            workerOverride: customWorker
        )
        #expect(workerOverride.workerURL == customWorker)
        #expect(workerOverride.sourceRootURL == resources.appending(path: "WiltedWorker/src", directoryHint: .isDirectory))
        #expect(PodcastPipelineSourceResolver.bundleState(
            workerURL: workerOverride.workerURL, sourceRootURL: workerOverride.sourceRootURL, resourcesURL: resources
        ) == .mixed)

        let sourceOverride = PodcastPipelineSourceResolver.resolve(
            resourcesURL: resources,
            homeDirectoryURL: root,
            sourceRootOverride: customSources
        )
        #expect(sourceOverride.workerURL == resources.appending(path: "WiltedWorker/Workers/wilted_pipeline.py"))
        #expect(sourceOverride.sourceRootURL == customSources)
        #expect(PodcastPipelineSourceResolver.bundleState(
            workerURL: sourceOverride.workerURL, sourceRootURL: sourceOverride.sourceRootURL, resourcesURL: resources
        ) == .mixed)
    }

    @Test func installedSourceCommitIgnoresEmptyBuildStamp() {
        #expect(PodcastPreparationBuildStamp.installedSourceCommit(info: ["WiltedSourceCommit": "abc1234567"]) == "abc1234567")
        #expect(PodcastPreparationBuildStamp.installedSourceCommit(info: ["WiltedSourceCommit": "  \n"]) == nil)
        #expect(PodcastPreparationBuildStamp.installedSourceCommit(info: [:]) == nil)
    }

    @Test func subprocessRunnerPreventsPythonBytecodeWrites() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("bytecode.sh")
        try "#!/bin/sh\ncat >/dev/null\nprintf '{\"ok\":true,\"bytecode\":\"%s\"}' \"$PYTHONDONTWRITEBYTECODE\"\n"
            .write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: 30
        ))
        let output = try await runner.run(request: Data("{}".utf8)) { _ in }
        let decoded = try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        #expect(decoded["bytecode"] as? String == "1")
    }

    @Test func subprocessRunnerNamesMissingRuntimeSourceBeforeLaunchingPython() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("worker.py")
        try Data("raise RuntimeError('should not launch')\n".utf8).write(to: worker)
        let missingSource = directory.appendingPathComponent("missing-runtime-src")
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/usr/bin/python3"),
            workerURL: worker,
            pythonPath: missingSource
        ))

        do {
            _ = try await runner.run(request: Data("{}".utf8)) { _ in }
            Issue.record("expected the missing runtime source preflight to fail")
        } catch let error as PodcastPreparationError {
            #expect(String(describing: error).contains(missingSource.appending(path: "wilted/execution_capability.py").path))
            #expect(String(describing: error).contains("restore Producer/Runtime/src"))
            #expect(String(describing: error).contains("WILTED_PIPELINE_PYTHONPATH"))
        }
    }

    /// The app is launched from Finder with a PATH that cannot find ffmpeg;
    /// the worker's PATH must, without losing anything the app inherited.
    @Test func workerPATHAppendsToolDirectoriesItDoesNotAlreadyHave() {
        let configuration = SubprocessPodcastPipelineRunner.Configuration(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: URL(fileURLWithPath: "/w.sh"),
            toolSearchPaths: ["/opt/homebrew/bin", "/usr/local/bin"]
        )
        #expect(configuration.workerPATH(inherited: "/usr/bin:/bin") == "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin")
        #expect(configuration.workerPATH(inherited: "/opt/homebrew/bin:/usr/bin") == "/opt/homebrew/bin:/usr/bin:/usr/local/bin")
        #expect(configuration.workerPATH(inherited: nil) == "/opt/homebrew/bin:/usr/local/bin")
        #expect(configuration.workerPATH(inherited: "::/usr/bin:") == "/usr/bin:/opt/homebrew/bin:/usr/local/bin")

        // Nothing inherited and nothing configured is still a usable PATH.
        let bare = SubprocessPodcastPipelineRunner.Configuration(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: URL(fileURLWithPath: "/w.sh"),
            toolSearchPaths: [""]
        )
        #expect(bare.workerPATH(inherited: "") == "/usr/bin:/bin:/usr/sbin:/sbin")
    }

    @Test func subprocessRunnerHandsTheWorkerTheExtendedPATH() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("path.sh")
        try """
        #!/bin/sh
        cat >/dev/null
        printf '{"ok":true,"path":"%s"}' "$PATH"
        """.write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: 30,
            toolSearchPaths: [directory.path]
        ))
        let output = try await runner.run(request: Data("{}".utf8)) { _ in }
        let decoded = try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        let path = try #require(decoded["path"] as? String)
        #expect(path.split(separator: ":").map(String.init).contains(directory.path))
        // Everything the app inherited is still there, ahead of the additions.
        if let inherited = ProcessInfo.processInfo.environment["PATH"] {
            #expect(path.hasPrefix(inherited.split(separator: ":", omittingEmptySubsequences: true).joined(separator: ":")))
        }
    }

    @Test func subprocessRunnerCarriesWorkerStderrTailInNoOutputError() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("crash.sh")
        try """
        #!/bin/sh
        printf 'Traceback (most recent call last):\\n  File "worker.py", line 42\\nValueError: boom\\n' >&2
        exit 1
        """.write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: 30
        ), retrySleep: { _ in })
        do {
            _ = try await runner.run(request: Data("{}".utf8)) { _ in }
            Issue.record("expected runner to fail with no-output")
        } catch let PodcastPreparationError.workerFailed(code, message) {
            #expect(code == "no-output")
            #expect(message.contains("ValueError: boom"))
            #expect(!message.contains("\n"))
            #expect(!message.contains("\r"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func subprocessRunnerCapsOversizedStderrInNoOutputError() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("noisy.sh")
        try """
        #!/bin/sh
        for i in $(seq 1 200); do
            printf 'noise line %03d: padding padding padding padding padding\\n' "$i" >&2
        done
        printf 'final error: noisy crash\\n' >&2
        exit 1
        """.write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: 30
        ), retrySleep: { _ in })
        do {
            _ = try await runner.run(request: Data("{}".utf8)) { _ in }
            Issue.record("expected runner to fail with no-output")
        } catch let PodcastPreparationError.workerFailed(code, message) {
            #expect(code == "no-output")
            #expect(message.contains("final error: noisy crash"))
            #expect(message.contains("…"))
            #expect(message.count <= 700)
            #expect(!message.contains("\n"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func subprocessRunnerExcludesProgressJSONFromStderrDiagnosticTail() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("progress_and_error.sh")
        try """
        #!/bin/sh
        printf '{"stage":"starting","detail":"initializing"}\\n' >&2
        printf 'Traceback (most recent call last):\\n' >&2
        printf '{"stage":"working","detail":"in progress"}\\n' >&2
        printf 'ValueError: failure after progress\\n' >&2
        exit 1
        """.write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: 30
        ))
        let statuses = StatusLog()
        do {
            _ = try await runner.run(request: Data("{}".utf8)) { progress in
                statuses.append(progress.stage, detail: progress.detail, fraction: progress.fraction)
            }
            Issue.record("expected runner to fail with no-output")
        } catch let PodcastPreparationError.workerFailed(code, message) {
            #expect(code == "no-output")
            #expect(statuses.stages == ["starting", "working"])
            #expect(message.contains("ValueError: failure after progress"))
            #expect(!message.contains("initializing"))
            #expect(!message.contains("in progress"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func workerOutputCollectorCutsDiagnosticTailOnUTF8BoundaryAt8KiB() {
        let collector = WorkerOutputCollector()
        let emoji = "😀"
        let line = String(repeating: emoji, count: 2500)
        collector.appendProgress(Data((line + "\n").utf8))
        collector.flushProgress()
        let tail = collector.diagnosticTail()
        #expect(tail.hasPrefix("…"))
        #expect(tail.count <= 600)
        #expect(!tail.contains("\u{FFFD}"))
    }

    @Test func subprocessRunnerCancellationTerminatesGrandchildrenInProcessGroup() async throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("grandchild.pid")
        let worker = directory.appendingPathComponent("worker.sh")
        try """
        #!/bin/sh
        exec python3 -c '
        import os, subprocess, time
        try:
            os.setpgid(0, 0)
        except OSError:
            pass
        child = subprocess.Popen(["sleep", "300"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        with open("\(pidFile.path)", "w") as f:
            f.write(str(child.pid) + "\\n")
            f.flush()
        while True:
            time.sleep(1)
        '
        """.write(to: worker, atomically: true, encoding: .utf8)

        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"),
            workerURL: worker,
            timeout: 30
        ))

        let runTask = Task {
            try await runner.run(request: Data("{}".utf8)) { _ in }
        }

        let pidDeadline = Date().addingTimeInterval(5)
        var pidString = ""
        while Date() < pidDeadline {
            if let data = try? Data(contentsOf: pidFile), !data.isEmpty {
                let candidate = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    pidString = candidate
                    break
                }
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let grandchildPID = try #require(pid_t(pidString))
        #expect(kill(grandchildPID, 0) == 0)

        runTask.cancel()

        do {
            _ = try await runTask.value
            Issue.record("expected cancellation error")
        } catch let error as PodcastPreparationError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let reapDeadline = Date().addingTimeInterval(5)
        var grandchildReaped = false
        while Date() < reapDeadline {
            if kill(grandchildPID, 0) == -1 && errno == ESRCH {
                grandchildReaped = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(grandchildReaped, "grandchild process \(grandchildPID) survived cancellation")
        if !grandchildReaped {
            _ = kill(grandchildPID, SIGKILL)
        }
    }
}
