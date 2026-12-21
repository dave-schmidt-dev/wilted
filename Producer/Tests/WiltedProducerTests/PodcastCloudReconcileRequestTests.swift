import XCTest
@testable import WiltedProducer

/// The app's Cloud reconcile questions to the worker: the request it writes and the answers it reads.
final class PodcastCloudReconcileRequestTests: XCTestCase {
    private let id = "123e4567-e89b-42d3-a456-426614174000"
    private let config = PodcastCloudTranscriptionConfig(
        project: "wilted-test-proj", region: "us-central1", bucket: "wilted-test-bucket",
        repository: "wilted-transcription", job: "wilted-transcription",
        serviceAccount: "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
        imageDigest: "sha256:" + String(repeating: "a", count: 64), storeDirectory: "/tmp/store")

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testFindExecutionRequestNamesTheModeIDAndStartAndNoAudio() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let data = try PodcastPreparationPipeline.cloudReconcileRequest(
            PodcastCloudReconcileRequest(mode: .findExecution, requestID: id, startedAt: start, cloud: config),
            workDirectory: URL(fileURLWithPath: "/tmp/work"))
        let request = try object(data)
        XCTAssertEqual(request["operation"] as? String, "cloud-reconcile")
        XCTAssertEqual(request["mode"] as? String, "findExecution")
        XCTAssertEqual(request["requestID"] as? String, id)
        XCTAssertEqual(request["startedAt"] as? Double, 1_800_000_000)
        XCTAssertNil(request["audioPath"])
        let cloud = try XCTUnwrap(request["cloudTranscript"] as? [String: Any])
        XCTAssertEqual(cloud["job"] as? String, "wilted-transcription")
    }

    func testReuseRequestCarriesTheSourceHashAndAudio() throws {
        let data = try PodcastPreparationPipeline.cloudReconcileRequest(
            PodcastCloudReconcileRequest(
                mode: .reuseRequestID, requestID: id, sourceHash: "sha256:abc",
                audioURL: URL(fileURLWithPath: "/tmp/a.mp3"), cloud: config),
            workDirectory: URL(fileURLWithPath: "/tmp/work"))
        let request = try object(data)
        XCTAssertEqual(request["mode"] as? String, "reuseRequestID")
        XCTAssertEqual(request["sourceHash"] as? String, "sha256:abc")
        XCTAssertEqual(request["audioPath"] as? String, "/tmp/a.mp3")
    }

    func testAnswersAreReadStrictlyAndAnythingElseIsNeverAnAbsence() {
        func answer(_ json: String) -> PodcastCloudReconcileAnswer { .parse(Data(json.utf8)) }
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"found","executionName":"wilted-transcription-abc12"}"#),
                       .found(executionName: "wilted-transcription-abc12"))
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"absent"}"#), .absent)
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"unknown","reason":"unreadable-list"}"#), .unknown)
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"saved"}"#), .saved)
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"missing"}"#), .resultMissing)
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"unusable"}"#), .resultUnusable)
        XCTAssertEqual(answer(#"{"ok":false,"code":"audio-decode-failed"}"#), .decodeFailed)
        XCTAssertEqual(answer(#"{"ok":false,"code":"cloud-auth"}"#), .failed)
        // A found answer with a bad name is unknown, never found and never absent.
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"found","executionName":"-Bad Name"}"#), .unknown)
        XCTAssertEqual(answer(#"{"ok":true,"outcome":"something-new"}"#), .failed)
        XCTAssertEqual(answer("not json"), .failed)
        XCTAssertEqual(answer("[]"), .failed)
    }
}
