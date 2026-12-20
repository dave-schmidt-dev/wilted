import Darwin
import Foundation
import Testing
@testable import WiltedProducer

/// Cancelling a Cloud-mode worker kills its whole process group at once, so
/// its gcloud children die with it. Shell scripts stand in for the Python
/// worker and its children; no real gcloud or network is involved.
@Suite("Cloud worker process-group kill", .serialized)
struct SubprocessPodcastPipelineRunnerCloudKillTests {
    private func waitForPID(at url: URL, timeout: TimeInterval = 5) async throws -> pid_t {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CancellationError()
    }

    private func isGone(_ pid: pid_t, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if kill(pid, 0) == -1, errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    /// A worker that records its own and a background child's PID, then waits.
    private func fixture(ignoreTerm: Bool) throws -> (directory: URL, worker: URL, workerPID: URL, childPID: URL) {
        let directory = OwnedTestTemp.root.appendingPathComponent("cloud-kill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let workerPID = directory.appendingPathComponent("worker.pid")
        let childPID = directory.appendingPathComponent("child.pid")
        let worker = directory.appendingPathComponent("worker.sh")
        let trap = ignoreTerm ? "trap '' TERM\n" : ""
        try """
        #!/bin/sh
        \(trap)echo $$ > "\(workerPID.path)"
        /bin/sleep 300 &
        echo $! > "\(childPID.path)"
        printf '{"stage":"cloud.run","detail":"started"}\\n' >&2
        cat > /dev/null
        wait
        """.write(to: worker, atomically: true, encoding: .utf8)
        return (directory, worker, workerPID, childPID)
    }

    private func runner(_ worker: URL, grace: TimeInterval) -> SubprocessPodcastPipelineRunner {
        SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker,
            timeout: 60, toolSearchPaths: [], priority: .normal, terminationGrace: grace))
    }

    @Test func quittingKillsACloudWorkerAndItsChildWithoutGrace() async throws {
        SubprocessPodcastPipelineRunner.setAppTerminating(true)
        defer { SubprocessPodcastPipelineRunner.setAppTerminating(false) }
        let f = try fixture(ignoreTerm: true)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let runner = runner(f.worker, grace: 30)
        let request = Data(#"{"cloudTranscript":{"job":"fake"}}"#.utf8)
        let run = Task { try await runner.run(request: request) { _ in } }
        let workerPID = try await waitForPID(at: f.workerPID)
        let childPID = try await waitForPID(at: f.childPID)
        defer { _ = killpg(workerPID, SIGKILL); _ = kill(childPID, SIGKILL) }
        #expect(kill(childPID, 0) == 0)

        let started = ContinuousClock.now
        run.cancel()
        do {
            _ = try await run.value
            Issue.record("expected a cancellation")
        } catch let error as PodcastPreparationError {
            #expect(error == .cancelled)
        }
        #expect(ContinuousClock.now - started < .seconds(2), "no 30 s SIGTERM grace for a Cloud worker")
        #expect(await isGone(workerPID), "the worker survived cancellation")
        #expect(await isGone(childPID), "the worker's child survived cancellation")
    }

    @Test func cancellingACloudWorkerWithoutQuitGetsSIGTERMSoItCancelsItsExecution() async throws {
        let f = try fixture(ignoreTerm: false)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let marker = f.directory.appendingPathComponent("terminated")
        try """
        #!/bin/sh
        trap 'echo term > "\(marker.path)"; exit 0' TERM
        echo $$ > "\(f.workerPID.path)"
        while :; do /bin/sleep 0.05; done
        """.write(to: f.worker, atomically: true, encoding: .utf8)
        let runner = runner(f.worker, grace: 5)
        let run = Task { try await runner.run(request: Data(#"{"cloudTranscript":{"job":"fake"}}"#.utf8)) { _ in } }
        _ = try await waitForPID(at: f.workerPID)
        try await Task.sleep(for: .milliseconds(100))
        run.cancel()
        _ = try? await run.value
        #expect(FileManager.default.fileExists(atPath: marker.path),
                "a plain Cancel lets the Cloud worker cancel its execution and delete its objects")
    }

    @Test func aLocalWorkerStillGetsSIGTERMFirst() async throws {
        let f = try fixture(ignoreTerm: false)
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let marker = f.directory.appendingPathComponent("terminated")
        // Replace the worker with one that records SIGTERM before exiting.
        try """
        #!/bin/sh
        trap 'echo term > "\(marker.path)"; exit 0' TERM
        echo $$ > "\(f.workerPID.path)"
        while :; do /bin/sleep 0.05; done
        """.write(to: f.worker, atomically: true, encoding: .utf8)
        let runner = runner(f.worker, grace: 5)
        let run = Task { try await runner.run(request: Data("{}".utf8)) { _ in } }
        _ = try await waitForPID(at: f.workerPID)
        try await Task.sleep(for: .milliseconds(100))
        run.cancel()
        _ = try? await run.value
        #expect(FileManager.default.fileExists(atPath: marker.path), "a Local worker still receives SIGTERM first")
    }

    @Test func onlyRequestsWithACloudConfigurationAreCloudMode() {
        #expect(SubprocessPodcastPipelineRunner.isCloudRequest(Data(#"{"cloudTranscript":{}}"#.utf8)))
        #expect(!SubprocessPodcastPipelineRunner.isCloudRequest(Data("{}".utf8)))
        #expect(!SubprocessPodcastPipelineRunner.isCloudRequest(Data("not json".utf8)))
    }
}
