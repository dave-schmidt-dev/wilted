import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// The transcription precision choice: a snapshot field that keeps the
/// transcript and cut stages on one model and leaves every 16-bit snapshot,
/// digest and worker request byte-identical to what it was before the choice.
extension PodcastPreparationPipelineTests {
    @Test func eightBitPolicySnapshotRoundTripsWithoutChangingSixteenBitBytes() throws {
        let sixteen = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let eight = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionPrecision: .eightBit, removeAds: true)

        let sixteenJSON = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(sixteen)) as? [String: Any])
        #expect(Set(sixteenJSON.keys) == Set(["transcriptPolicy", "removeAds"]))

        let eightData = try JSONEncoder().encode(eight)
        let eightJSON = try JSONSerialization.jsonObject(with: eightData) as? [String: Any]
        #expect(eightJSON?["transcriptionPrecision"] as? String == "eightBit")
        #expect(try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: eightData) == eight)
    }

    @Test func precisionDigestLeavesSixteenBitAloneAndDistinguishesEightBit() {
        let sixteen = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let explicitlySixteen = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionPrecision: .sixteenBit, removeAds: true)
        let eight = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionPrecision: .eightBit, removeAds: true)

        #expect(PodcastPreparationPipeline.policyDigest(explicitlySixteen)
            == PodcastPreparationPipeline.policyDigest(sixteen))
        #expect(PodcastPreparationPipeline.policyDigest(eight)
            != PodcastPreparationPipeline.policyDigest(sixteen))
    }

    /// The transcript stage names the model the cut stage receives, so a
    /// preference changed between them cannot split the precision and leave the
    /// cut reading a cue list from another model.
    @Test(arguments: PodcastTranscriptionPrecision.allCases)
    func precisionReachesBothStagesOfOnePreparation(
        precision: PodcastTranscriptionPrecision
    ) async throws {
        let fixture = try await Fixture(labelled: true)
        defer { fixture.remove() }
        let worker = WorkerStub(response: Fixture.cuttingStubResponse(), writesCutAudio: Fixture.cuttingAudio)
        let policy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionPrecision: precision, removeAds: true)

        _ = try await fixture.pipeline(worker).prepare(episodeID: fixture.episodeID, policy: policy)

        let requests = try await worker.allRequests().map {
            try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any])
        }
        #expect(requests.map { $0["adStage"] as? String } == ["transcript", "cut"])
        #expect(requests.map { $0["alignedTranscriptModel"] as? String }
            == [precision.alignedTranscriptModel, precision.alignedTranscriptModel])
        #expect(precision.alignedTranscriptModel
            == (precision == .sixteenBit ? PodcastPreparationPipeline.alignedTranscriptModel
                : PodcastPreparationPipeline.alignedTranscriptInt8Model))
    }
}
