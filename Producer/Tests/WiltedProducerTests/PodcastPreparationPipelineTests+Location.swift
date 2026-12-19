import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// The transcription location: local models and the Google Cloud job are
/// distinct admitted identities, with the Cloud image digest bound into the
/// snapshot, policy digest and worker request. Unknown snapshots fail closed.
extension PodcastPreparationPipelineTests {
    static let cloudImageDigest = "sha256:" + String(repeating: "a", count: 64)
    static let otherCloudImageDigest = "sha256:" + String(repeating: "b", count: 64)

    static func cloudConfigDocument(imageDigest: String = cloudImageDigest) -> [String: Any] {
        [
            "version": 1,
            "project": "wilted-test-project",
            "region": "us-central1",
            "bucket": "wilted-transcription-wilted-test-project",
            "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-project.iam.gserviceaccount.com",
            "imageDigest": imageDigest,
        ]
    }

    @discardableResult
    static func writeCloudConfig(
        in directory: URL, imageDigest: String = cloudImageDigest
    ) throws -> PodcastCloudTranscriptionConfig {
        let url = directory.appendingPathComponent(
            PodcastCloudTranscriptionConfig.fileName, isDirectory: false)
        let data = try JSONSerialization.data(
            withJSONObject: cloudConfigDocument(imageDigest: imageDigest), options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return try #require(PodcastCloudTranscriptionConfig.load(from: url))
    }

    @Test func missingModelDecodesLocalAndUnknownModelSnapshotIsRejected() async throws {
        let legacy = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","removeAds":false}"#.utf8))
        #expect(legacy.transcriptionModel == .parakeet)
        #expect(legacy.alignedTranscriptModel == "mlx-community/parakeet-tdt-0.6b-v3")
        #expect(legacy.transcriptionRevisionIsCurrent)

        let unknown = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"future-model","removeAds":false}"#.utf8))
        #expect(unknown.unrecognizedTranscriptionModel == "future-model")
        #expect(!unknown.transcriptionRevisionIsCurrent)
        do {
            try PodcastPreparationPipeline.requireCurrentTranscriptionRevision(unknown)
            Issue.record("an unknown model snapshot must fail closed")
        } catch PodcastPreparationError.workerFailed(let code, _) {
            #expect(code == "transcription-model-unsupported")
        }

        let fixture = try await Fixture(labelled: false)
        defer { fixture.remove() }
        let worker = WorkerStub(response: Fixture.cuttingStubResponse(), writesCutAudio: Fixture.cuttingAudio)
        do {
            _ = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: unknown)
            Issue.record("an unknown model snapshot must never run as local")
        } catch PodcastPreparationError.workerFailed(let code, _) {
            #expect(code == "transcription-model-unsupported")
        }
        #expect(try await worker.allRequests().isEmpty)
    }

    @Test func localAndCloudHaveDifferentPolicyDigestsAndCacheIdentities() throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try Self.writeCloudConfig(in: directory)
        let local = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let cloud = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud,
            cloudTranscription: config, removeAds: true)

        #expect(cloud.transcriptionModel == .cloud)
        #expect(cloud.transcriptionModelRevision == Self.cloudImageDigest)
        #expect(cloud.alignedTranscriptModel == "cloud-parakeet-0.6b-v3-int8")
        #expect(local.alignedTranscriptModel == "mlx-community/parakeet-tdt-0.6b-v3")
        // The aligned cache key and cloud store key both name the model identity,
        // so local and cloud never share a cache entry for the same episode.
        #expect(local.alignedTranscriptModel != cloud.alignedTranscriptModel)
        #expect(PodcastPreparationPipeline.policyDigest(local)
            != PodcastPreparationPipeline.policyDigest(cloud))

        // A different admitted image digest changes the bound policy digest.
        let otherConfig = try Self.writeCloudConfig(in: directory, imageDigest: Self.otherCloudImageDigest)
        let otherCloud = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud,
            cloudTranscription: otherConfig, removeAds: true)
        #expect(PodcastPreparationPipeline.policyDigest(otherCloud)
            != PodcastPreparationPipeline.policyDigest(cloud))
    }

    @Test func cloudWorkerRequestCarriesCloudTranscriptAndNeverFallsBackToLocal() async throws {
        let fixture = try await Fixture(labelled: false)
        defer { fixture.remove() }
        let config = try Self.writeCloudConfig(in: fixture.root)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud,
            cloudTranscription: config, removeAds: false)
        let worker = WorkerStub(response: [
            "ok": true, "timing": "none", "audioPath": fixture.audioURL.path, "audioChanged": false,
        ])

        _ = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: policy)

        let data = try #require(await worker.lastRequest())
        let request = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(request["alignedTranscriptModel"] as? String == "cloud-parakeet-0.6b-v3-int8")
        let cloud = try #require(request["cloudTranscript"] as? [String: Any])
        #expect(Set(cloud.keys) == Set([
            "bucket", "job", "region", "imageDigest", "project", "storeDirectory",
        ]))
        #expect(cloud["bucket"] as? String == config.bucket)
        #expect(cloud["job"] as? String == config.job)
        #expect(cloud["region"] as? String == config.region)
        #expect(cloud["project"] as? String == config.project)
        #expect(cloud["imageDigest"] as? String == Self.cloudImageDigest)
        let storeDirectory = try #require(cloud["storeDirectory"] as? String)
        #expect(storeDirectory == config.storeDirectory)
        #expect(storeDirectory.hasPrefix("/"))
        #expect(storeDirectory.hasPrefix(fixture.root.path))

        // A Cloud snapshot with no admitted configuration fails before any worker
        // call, including the cut stage: it is never served by local speech.
        let unconfigured = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud, removeAds: false)
        let secondFixture = try await Fixture(labelled: false)
        defer { secondFixture.remove() }
        let secondWorker = WorkerStub(response: [
            "ok": true, "timing": "none", "audioPath": secondFixture.audioURL.path, "audioChanged": false,
        ])
        do {
            _ = try await secondFixture.pipeline(secondWorker).prepare(
                episodeID: secondFixture.episodeID, policy: unconfigured)
            Issue.record("a Cloud snapshot without its admitted configuration must fail closed")
        } catch PodcastPreparationError.workerFailed(let code, _) {
            #expect(code == "cloud-transcription-unavailable")
        }
        #expect(try await secondWorker.allRequests().isEmpty)
    }

    @Test func adRemovalOffRebuildKeepsCloudModelRevisionAndConfiguration() throws {
        let directory = try Fixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try Self.writeCloudConfig(in: directory)
        let cloud = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionModel: .cloud,
            cloudTranscription: config, removeAds: true)

        let rebuilt = PodcastPreparationPipeline.adRemovalOff(cloud)
        #expect(rebuilt.removeAds == false)
        #expect(rebuilt.transcriptionModel == .cloud)
        #expect(rebuilt.transcriptionModelRevision == Self.cloudImageDigest)
        #expect(rebuilt.cloudTranscription == config)
        #expect(rebuilt.alignedTranscriptModel == "cloud-parakeet-0.6b-v3-int8")
        #expect(rebuilt.transcriptionRevisionIsCurrent)

        // The admitted snapshot also round-trips with its model, revision and config.
        let decoded = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: JSONEncoder().encode(cloud))
        #expect(decoded == cloud)
        #expect(decoded.transcriptionModelRevision == Self.cloudImageDigest)
        #expect(decoded.cloudTranscription == config)
    }
}
