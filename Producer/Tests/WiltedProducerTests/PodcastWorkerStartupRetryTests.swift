import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite struct PodcastWorkerStartupRetryTests {
    /// The stderr sequence captured from the 01:00 incident: CPython's frozen
    /// `getpath` hit `EINTR` and the interpreter aborted before the worker
    /// script ran.
    private static let getpathEINTRSequence = """
        printf 'Exception ignored error evaluating path: \\n' >&2
        printf 'Traceback (most recent call last):\\n' >&2
        printf 'File "<frozen getpath>", line 353, in <module>\\n' >&2
        printf 'InterruptedError: [Errno 4] Interrupted system call\\n' >&2
        printf 'Fatal Python error: error evaluating path\\n' >&2
        printf 'Python runtime state: core initialized\\n' >&2
        exit 1
        """

    private static let getpathEINTRLines = [
        "Exception ignored error evaluating path:",
        "Traceback (most recent call last):",
        #"File "<frozen getpath>", line 353, in <module>"#,
        "InterruptedError: [Errno 4] Interrupted system call",
        "Fatal Python error: error evaluating path",
        "Python runtime state: core initialized"
    ]

    @Test func recognizesOnlyTheInterpreterStartupInterruption() {
        #expect(SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption(Self.getpathEINTRLines))
        // Negative controls: an ordinary traceback, a fatal error without the
        // interrupted system call, and the interrupted call without the getpath
        // abort are all ordinary crashes.
        #expect(!SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption(
            ["Traceback (most recent call last):", "KeyError: 'stage'", "exit status 1"]))
        #expect(!SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption(
            ["File \"<frozen getpath>\"", "Fatal Python error: error evaluating path"]))
        #expect(!SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption(
            ["InterruptedError: [Errno 4] Interrupted system call", "nothing fatal happened"]))
        #expect(!SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption([]))
        // A code or message a child supplies in JSON is never authority.
        #expect(!SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption(
            [#"{"code": "startup-interrupted", "message": "Fatal Python error: error evaluating path"}"#]))
    }

    @Test func classifiesStderrUsingLineBoundaries() {
        let unrelatedLine = "runtime warning | extra detail"
        let lines = [unrelatedLine] + Self.getpathEINTRLines
        let multiline = WorkerOutputCollector()
        multiline.appendProgress(Data((lines.joined(separator: "\n") + "\n").utf8))
        #expect(multiline.diagnosticLines() == lines)
        #expect(SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption(multiline.diagnosticLines()))

        let joinedLine = Self.getpathEINTRLines.joined(separator: " | ")
        let singleLine = WorkerOutputCollector()
        singleLine.appendProgress(Data((unrelatedLine + "\n" + joinedLine + "\n").utf8))
        #expect(singleLine.diagnosticLines() == [unrelatedLine, joinedLine])
        #expect(!SubprocessPodcastPipelineRunner.isInterpreterStartupInterruption(singleLine.diagnosticLines()))
        #expect(singleLine.diagnosticTail() == multiline.diagnosticTail())
    }

    /// The synthetic reproducer: a real subprocess that dies with the observed
    /// getpath EINTR sequence before reporting progress. The verdict is the
    /// pipeline's own startup interruption, not an ordinary no-output crash,
    /// all three bounded child launches are spent, the raw stderr is never
    /// republished in the error, and the run's journal is left open -- no
    /// terminal entry for a generation its caller may park.
    @Test(arguments: [nil, PodcastPreparationPipelineTests.NotSentShow.noLabellingServices, .switchOff])
    func startupInterruptionIsDistinctFromAnOrdinaryCrashAndLeavesTheJournalOpen(
        show: PodcastPreparationPipelineTests.NotSentShow?
    ) async throws {
        let fixture: PodcastPreparationPipelineTests.Fixture
        if let show {
            fixture = try await show.fixture()
        } else {
            fixture = try await PodcastPreparationPipelineTests.Fixture()
        }
        defer { fixture.remove() }
        let worker = fixture.root.appendingPathComponent("worker.sh")
        try ("printf x >> \"$0.launches\"\n" + Self.getpathEINTRSequence)
            .write(to: worker, atomically: true, encoding: .utf8)

        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker
        ), retrySleep: { _ in })
        let now = Date(timeIntervalSince1970: 1_700_000_200)
        let pipeline = fixture.pipeline(runner, now: { now })
        let running = try await fixture.store.readmitWorkTicket(kind: .podcastPreparation,
            subjectID: fixture.episodeID.rawValue, requestSequence: 1, to: .running, at: Timestamp(now))
        let attempt = try PreparationAttemptIdentity(requestSequence: 1, attemptCount: running.attemptCount)
        let requestID = PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        let store = fixture.store
        do {
            _ = try await pipeline.prepare(
                episodeID: fixture.episodeID,
                policy: PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: show != nil),
                attempt: attempt,
                deferStartupInterruption: { date in
                    guard let journal = try? await store.preparationJournal(for: requestID, attempt: attempt),
                          journal.contains(where: { $0.status.step == "pipeline.start" }) else { return false }
                    return (try? await store.deferRunningWorkTicketForStartupInterruption(
                        subjectID: running.subjectID, requestSequence: attempt.requestSequence,
                        attemptCount: attempt.attemptCount, at: Timestamp(date))) != nil
                }
            )
            Issue.record("the startup-interrupted run must not succeed")
        } catch let error as PodcastPreparationError {
            #expect(error == .workerStartupWaiting)
            #expect(!error.localizedDescription.contains("frozen getpath"),
                    "the captured stderr is never republished")
        }
        let attempts = try Data(contentsOf: worker.appendingPathExtension("launches"))
        #expect(attempts.count == 3, "an admitted attempt keeps its three bounded child starts")
        let entries = try await fixture.store.preparationJournal(for: requestID)
        #expect(!entries.contains { $0.status.terminal },
                "a startup-interrupted generation is left open for its caller to park")
        let notSent = entries.filter { $0.status.step == "ads.not-sent" }
        #expect(notSent.count == (show == nil ? 0 : 1))
        #expect(notSent.first?.status.evidence?.kind == show?.reason.kind)
        #expect(!entries.contains { $0.status.step == "ads.label.start" })
        #expect((fixture.sender?.requestCount ?? 0) == 0)
        #expect((fixture.labelling?.counter.count ?? 0) == 0)
        let parked = try #require(try await store.workTicket(kind: .podcastPreparation, subjectID: running.subjectID))
        #expect(parked.state == .deferred)
        #expect(parked.requestSequence == attempt.requestSequence)
        #expect(parked.attemptCount == attempt.attemptCount)
        #expect(parked.failureKind == WorkTicketStartupInterruption.interrupted.rawValue)
        #expect(parked.nextEligibleAt == Timestamp(now.addingTimeInterval(15 * 60)))
    }

    /// The same fatal text after the worker already reported progress is an
    /// ordinary crash: the startup-interruption verdict covers only a child
    /// that died before doing any work.
    @Test func startupInterruptionTextAfterWorkerProgressIsAnOrdinaryCrash() async throws {
        try await checkWorker(
            "printf '{\"stage\":\"transcript.fetching\"}\\n' >&2\n" + Self.getpathEINTRSequence,
            launches: 1, succeeds: false)
    }

    /// A child that claims the startup-interruption verdict through JSON it
    /// prints is not believed: the classification is the runner's own, made
    /// from the interpreter's fixed fatal markers.
    @Test func aChildSuppliedCodeIsNeverStartupInterruptionAuthority() async throws {
        try await checkWorker("""
            printf '{"ok":false,"code":"startup-interrupted","message":"invented error"}'
            exit 1
            """, launches: 1, succeeds: false, expectedCode: "startup-interrupted")
    }

    @Test func aGenericCrashBeforeTheGetpathFailuresDisqualifiesReplay() async throws {
        try await checkWorker(
            "[ \"$(wc -c < \"$0.launches\")\" -gt 1 ] || exit 1\n" + Self.getpathEINTRSequence,
            launches: 3, succeeds: false)
    }

    @Test func cancellationBeforeDispatchDoesNotLaunchOrWait() async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        let worker = fixture.root.appendingPathComponent("worker.sh")
        try ("printf x >> \"$0.launches\"\n" + Self.getpathEINTRSequence)
            .write(to: worker, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker
        ), retrySleep: { _ in Issue.record("a cancelled run cannot wait for a retry") })
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.run(request: Data(), onProgress: { _ in })
        }
        await #expect(throws: PodcastPreparationError.cancelled) { _ = try await task.value }
        #expect(!FileManager.default.fileExists(atPath: worker.appendingPathExtension("launches").path))
    }

    @Test func retriesStartupCrashAndCompletesPreparation() async throws {
        try await checkWorker("""
        [ "$(wc -c < "$0.launches")" -gt 1 ] || exit 1
        cat >/dev/null
        cat "$0.response"
        """, launches: 2, succeeds: true)
    }

    @Test func failsPreparationAfterThreeStartupCrashes() async throws {
        try await checkWorker("exit 1", launches: 3, succeeds: false)
    }

    @Test func failsWithoutRetryAfterWorkerProgress() async throws {
        try await checkWorker("""
        printf '{"stage":"working"}' >&2
        exit 1
        """, launches: 1, succeeds: false)
    }

    private func checkWorker(_ script: String, launches: Int, succeeds: Bool,
                             expectedCode: String = "no-output") async throws {
        let fixture = try await PodcastPreparationPipelineTests.Fixture()
        defer { fixture.remove() }
        let worker = fixture.root.appendingPathComponent("worker.sh")
        try ("printf x >> \"$0.launches\"\n" + script).write(to: worker, atomically: true, encoding: .utf8)
        let response = try JSONSerialization.data(withJSONObject: [
            "ok": true, "protocolVersion": 2, "timing": "none",
            "audioPath": fixture.audioURL.path, "audioChanged": false,
            "report": ["outcome": "disabled", "rawNominations": [[String: Any]]()] as [String: Any]
        ])
        try response.write(to: worker.appendingPathExtension("response"))

        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker
        ), retrySleep: { _ in })
        let pipeline = fixture.pipeline(runner)
        do {
            _ = try await pipeline.prepare(
                episodeID: fixture.episodeID,
                policy: PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: false)
            )
            #expect(succeeds)
        } catch let PodcastPreparationError.workerFailed(code, _) {
            #expect(!succeeds)
            #expect(code == expectedCode)
        }
        let attempts = try Data(contentsOf: worker.appendingPathExtension("launches"))
        #expect(attempts.count == launches)
        let entries = try await fixture.store.preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: fixture.episodeID)
        )
        let terminal = try #require(entries.last { $0.status.terminal })
        #expect(terminal.status.stage == (succeeds ? .completed : .failed))
    }
}
