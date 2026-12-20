import Foundation
import Testing
@testable import WiltedProducer

struct SubprocessPipelineTimeoutEnvTests {
    @Test func workerEnvironmentExportsConfiguredPipelineTimeout() async throws {
        let directory = OwnedTestTemp.root.appendingPathComponent(
            "pipeline-timeout-env-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let worker = directory.appendingPathComponent("timeout-worker.sh")
        try """
        #!/bin/sh
        cat >/dev/null
        printf '{"stage":"started"}\\n' >&2
        printf '%s' "$WILTED_PIPELINE_TIMEOUT_S" > "$(dirname "$0")/exported-timeout"
        printf '{"ok":true}'
        """.write(to: worker, atomically: true, encoding: .utf8)
        let timeout: TimeInterval = 90
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: worker, timeout: timeout))
        let output = try await runner.run(request: Data("{}".utf8)) { _ in }
        let result = try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        #expect(result["ok"] as? Bool == true)
        let recorded = try String(
            contentsOf: directory.appendingPathComponent("exported-timeout"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let exported = try #require(Double(recorded), "worker did not receive WILTED_PIPELINE_TIMEOUT_S")
        #expect(exported == timeout, "worker read WILTED_PIPELINE_TIMEOUT_S=\(recorded)")
    }
}
