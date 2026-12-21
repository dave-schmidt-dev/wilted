import Foundation
import Testing
@testable import WiltedProducer

@Suite("Preparation worker failure summary")
struct PreparationWorkerFailureSummaryTests {
    private static let producerRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func carriesCategoryUUIDExitStatusAndElapsedSeconds() {
        let id = "5E3F1C2A-0000-4000-8000-0123456789AB"
        let summary = PreparationWorkerFailureSummary(
            category: .noOutput, requestID: id, exitStatus: 7, elapsedSeconds: 12.34)
        #expect(summary.category == .noOutput)
        #expect(summary.requestID == id.lowercased())
        #expect(summary.exitStatus == 7)
        #expect(summary.elapsedSeconds == 12.34)
        #expect(summary.renderedText.contains("category=no-output"))
        #expect(summary.renderedText.contains("request=\(id.lowercased())"))
        #expect(summary.renderedText.contains("exit=7"))
        #expect(summary.renderedText.contains("elapsed=12.3s"))
    }

    @Test func rejectsARequestIDThatIsNotAUUID() {
        for bad in ["https://example.com/feed?token=abc", "/Users/someone/episode.mp3", "not-a-uuid", ""] {
            let summary = PreparationWorkerFailureSummary(
                category: .workerError, requestID: bad, exitStatus: nil, elapsedSeconds: 1)
            #expect(summary.requestID == nil)
            #expect(!summary.renderedText.contains(bad) || bad.isEmpty)
            #expect(summary.renderedText.contains("request=none"))
        }
        let missing = PreparationWorkerFailureSummary(
            category: .timedOut, requestID: nil, exitStatus: nil, elapsedSeconds: -5)
        #expect(missing.requestID == nil)
        #expect(missing.elapsedSeconds == 0)
        #expect(missing.renderedText.contains("exit=none"))
    }

    @Test func readsOnlyAUUIDRequestIDFromTheRequest() {
        let id = UUID().uuidString
        #expect(PreparationWorkerFailureSummary.requestID(in: Data(#"{"requestID":"\#(id)"}"#.utf8)) == id.lowercased())
        #expect(PreparationWorkerFailureSummary.requestID(in: Data(#"{"requestID":"https://x.test/a"}"#.utf8)) == nil)
        #expect(PreparationWorkerFailureSummary.requestID(in: Data("{}".utf8)) == nil)
        #expect(PreparationWorkerFailureSummary.requestID(in: Data("not json".utf8)) == nil)
    }

    @Test func aNoOutputFailureLeaksNeitherStderrContentIntoTheMessageNorTheSummary() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-failure-summary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("leaky.sh")
        try """
        #!/bin/sh
        cat >/dev/null
        printf 'fetching https://private.example.test/feed.xml?token=hunter2\\n' >&2
        printf 'transcript: the quick brown fox discussed a confidential merger\\n' >&2
        exit 3
        """.write(to: worker, atomically: true, encoding: .utf8)
        let id = UUID().uuidString
        let request = Data(#"{"requestID":"\#(id)"}"#.utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: 30
        ), retrySleep: { _ in })
        let started = Date()
        do {
            _ = try await runner.run(request: request) { _ in }
            Issue.record("expected a no-output failure")
        } catch let PodcastPreparationError.workerFailed(code, message) {
            #expect(code == "no-output")
            let summary = PreparationWorkerFailureSummary(
                category: .noOutput, requestID: PreparationWorkerFailureSummary.requestID(in: request),
                exitStatus: 3, elapsedSeconds: Date().timeIntervalSince(started))
            for text in [message, summary.renderedText] {
                #expect(!text.contains("https://"))
                #expect(!text.contains("private.example.test"))
                #expect(!text.contains("hunter2"))
                #expect(!text.contains("quick brown fox"))
                #expect(!text.contains("confidential"))
                #expect(!text.contains(directory.path))
            }
            #expect(message == "the worker exited with status 3 and produced no result")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    /// Cross-language allowlist: every category is a fixed raw value, and each failure code a category
    /// stands for exists as a literal in the runner or in the worker source. Adding a category without a
    /// matching code (or a code the sources do not use) fails here.
    @Test func categoriesMatchTheFailureCodesTheRunnerAndWorkerUse() throws {
        #expect(Set(PreparationWorkerFailureSummary.Category.allCases.map(\.rawValue))
            == ["no-output", "interrupted", "launch-failed", "timed-out", "worker-error"])
        let runner = try String(contentsOf: Self.producerRoot.appendingPathComponent(
            "Sources/WiltedProducer/Preparation/SubprocessPodcastPipelineRunner.swift"), encoding: .utf8)
        let worker = try String(contentsOf: Self.producerRoot.appendingPathComponent(
            "Workers/wilted_pipeline.py"), encoding: .utf8)
        var codeless: Set<String> = []
        for category in PreparationWorkerFailureSummary.Category.allCases {
            if category.failureCodes.isEmpty { codeless.insert(category.rawValue) }
            for code in category.failureCodes {
                #expect(runner.contains("\"\(code)\"") || worker.contains("\"\(code)\""),
                        "code \(code) for \(category.rawValue) is not in the runner or worker source")
            }
        }
        // Only interruption and timeout are signalled by an error case instead of a code string.
        #expect(codeless == ["interrupted", "timed-out"])
        // Every code the worker source emits that the runner maps stays inside one category.
        let mapped = PreparationWorkerFailureSummary.Category.allCases.flatMap(\.failureCodes)
        #expect(Set(mapped).count == mapped.count, "a failure code maps to two categories")
    }
}
