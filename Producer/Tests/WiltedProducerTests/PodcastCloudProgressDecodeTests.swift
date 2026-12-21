import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// The worker's `cloud.submitted` record, through the real subprocess runner and into the journal.
/// A shell script stands in for the Python worker; no gcloud and no network are involved.
extension PodcastPreparationPipelineTests {
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [PodcastPreparationProgress] = []
        var values: [PodcastPreparationProgress] { lock.withLock { rows } }
        func append(_ row: PodcastPreparationProgress) { lock.withLock { rows.append(row) } }
    }

    private static let cloudRequestID = "123e4567-e89b-42d3-a456-426614174000"

    @Test func aSubmittedLineGivesTheExecutionNameAndRequestIDInProgressAndJournal() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let script = fixture.root.appendingPathComponent("cloud-worker.sh")
        try """
        #!/bin/sh
        cat > /dev/null
        printf '{"stage":"cloud.run","detail":"starting job wilted-transcription","fraction":0.0}\\n' >&2
        printf '{"stage":"cloud.submitted","detail":"job wilted-transcription submitted","executionName":"wilted-transcription-abc12","requestID":"\(Self.cloudRequestID)"}\\n' >&2
        printf '{"stage":"cloud.submitted","detail":"bad","executionName":""}\\n' >&2
        printf '{"ok":true}'
        """.write(to: script, atomically: true, encoding: .utf8)
        let runner = SubprocessPodcastPipelineRunner(configuration: .init(
            interpreterURL: URL(fileURLWithPath: "/bin/sh"), workerURL: script,
            timeout: 30, toolSearchPaths: [], priority: .normal, terminationGrace: 1))
        let collected = Collected()
        _ = try await runner.run(request: Data(#"{"cloudTranscript":{"job":"fake"}}"#.utf8)) { collected.append($0) }

        let rows = collected.values
        let run = try #require(rows.first { $0.stage == "cloud.run" })
        #expect(run.executionName == nil && run.requestID == nil, "cloud.run names no execution")
        let submitted = try #require(rows.first { $0.stage == "cloud.submitted" && $0.executionName != nil })
        #expect(submitted.executionName == "wilted-transcription-abc12")
        #expect(submitted.requestID == UUID(uuidString: Self.cloudRequestID))
        #expect(rows.filter { $0.stage == "cloud.submitted" }.last?.executionName == nil, "an empty name is dropped")

        // The same decoded records, replayed through a pipeline run, reach the journalled status.
        let ticket = try await fixture.store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: fixture.episodeID.rawValue, requestSequence: 1,
            to: .running, at: Timestamp(Date(timeIntervalSince1970: 1_700_000_150)))
        let attempt = try PreparationAttemptIdentity(
            requestSequence: ticket.requestSequence, attemptCount: ticket.attemptCount)
        let worker = WorkerStub(
            response: ["ok": true, "timing": "none", "audioPath": fixture.audioURL.path, "audioChanged": false],
            progress: rows)
        _ = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, attempt: attempt)
        let journal = try await fixture.store.preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: fixture.episodeID))
        let status = try #require(journal.map(\.status).first { $0.executionName != nil })
        #expect(status.step == "cloud.submitted")
        #expect(status.executionName == "wilted-transcription-abc12")
        #expect(status.requestID == Self.cloudRequestID)
        #expect(journal.map(\.status).filter { $0.step != "cloud.submitted" }.allSatisfy { $0.executionName == nil && $0.requestID == nil })

        let encoded = try JSONEncoder().encode(status)
        #expect(try JSONDecoder().decode(PreparationStatus.self, from: encoded) == status)
    }
}
