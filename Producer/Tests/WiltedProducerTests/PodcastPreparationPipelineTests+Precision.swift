import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

/// The transcription model and precision choices: snapshot fields that keep the
/// transcript and cut stages on one model and leave every Parakeet 16-bit and
/// 8-bit snapshot, digest and worker request byte-identical to prior releases.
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

    @Test func cohereSnapshotDecodesLegacyAndUnknownToParakeetAndPinsDigestWithRevision() throws {
        let legacyJSON = Data(#"{"transcriptPolicy":"bestAvailable","removeAds":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: legacyJSON)
        #expect(decodedLegacy.transcriptionModel == .parakeet)
        #expect(decodedLegacy.alignedTranscriptModel == "mlx-community/parakeet-tdt-0.6b-v3")

        let unknownJSON = Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"futureModel","removeAds":true}"#.utf8
        )
        let decodedUnknown = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: unknownJSON)
        #expect(decodedUnknown.transcriptionModel == .parakeet)

        let cohereSixteen = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable,
            transcriptionModel: .cohere2BQ4,
            transcriptionPrecision: .sixteenBit,
            removeAds: true
        )
        let cohereEight = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable,
            transcriptionModel: .cohere2BQ4,
            transcriptionPrecision: .eightBit,
            removeAds: true
        )
        #expect(cohereSixteen.alignedTranscriptModel == "cohere-transcribe-2.0-q4")
        #expect(cohereEight.alignedTranscriptModel == "cohere-transcribe-2.0-q4")

        let roundTripped = try JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self,
            from: JSONEncoder().encode(cohereSixteen)
        )
        #expect(roundTripped == cohereSixteen)

        // Literal digests the pre-change (main) policyDigest produced for these two policies:
        // SHA-256 of "bestAvailable" 0x00 0x01, with and without 0x00 + "transcriptionPrecision8Bit".
        let expectedSixteenDigest = "sha256:aba0d63d8fa246707f5baeaf453159ccda1392c7fc912c7c3ba4edb968c311ca"
        let expectedEightDigest = "sha256:00eca9369f1747278a3a7be273033c9d78a25fc539d0b33639b7c7e2418bc415"

        let sixteen = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let eight = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable, transcriptionPrecision: .eightBit, removeAds: true
        )
        #expect(PodcastPreparationPipeline.policyDigest(sixteen) == expectedSixteenDigest)
        #expect(PodcastPreparationPipeline.policyDigest(eight) == expectedEightDigest)

        let cohereDigest = PodcastPreparationPipeline.policyDigest(cohereSixteen)
        #expect(cohereDigest != expectedSixteenDigest)
        #expect(cohereDigest != expectedEightDigest)
        #expect(PodcastPreparationPipeline.policyDigest(cohereEight) == cohereDigest)
        #expect(PodcastTranscriptionModel.cohere2BQ4Revision == "46ce3bb1af85663f7e4fdb051325b734f49a3a26")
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

    @Test func cohereReachesBothStagesAndFailedOrCancelledPrepareAgainKeepsPublishedCutCuesAndAudio() async throws {
        let fixture = try await Fixture(labelled: true)
        defer { fixture.remove() }

        let parakeetPolicy = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let coherePolicy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: .bestAvailable,
            transcriptionModel: .cohere2BQ4,
            transcriptionPrecision: .eightBit,
            removeAds: true
        )

        let published = try await fixture.pipeline(Fixture.cuttingStub()).prepare(
            episodeID: fixture.episodeID, policy: parakeetPolicy
        )
        let originalCues = try #require(published.transcript.cues)
        #expect(!originalCues.isEmpty)
        let originalBytes = try Data(contentsOf: published.mediaURL)

        // Switching the policy in force offers explicit Prepare Again without touching the published cut.
        let cohereLabelledDigest = PodcastPreparationPipeline.policyDigest(
            coherePolicy,
            labelled: fixture.labelledProvenance
        )
        let candidates = try await fixture.store.podcastEpisodesToPrepareAgain(
            labelledDigestInForce: { _, _ in cohereLabelledDigest }
        )
        guard let target = candidates.first else {
            Issue.record("expected episode to become a Prepare Again candidate after switching to Cohere")
            return
        }
        #expect(target.episodeID == fixture.episodeID)

        // 1. Failed re-preparation under Cohere policy leaves the published revision, cues, and audio intact.
        let stagedFailure = try fixture.staged(Fixture.originalBody)
        do {
            _ = try await fixture.pipeline(ProbingWorker {}).prepareAgain(
                candidate: target, stage: { stagedFailure }, policy: coherePolicy
            )
            Issue.record("expected failed Cohere Prepare Again to throw PodcastPreparationError")
        } catch is PodcastPreparationError {}
        let afterFailure = try #require(try await fixture.store.readyRevision(for: fixture.episodeID))
        #expect(afterFailure.revision.revisionID == published.revision.revisionID)
        #expect(try Data(contentsOf: afterFailure.mediaURL) == originalBytes)
        #expect(try await fixture.store.transcript(
            for: fixture.episodeID, revisionID: published.revision.revisionID
        )?.cues == originalCues)

        // 2. Cancelled re-preparation under Cohere policy leaves the published revision, cues, and audio intact.
        let stagedCancel = try fixture.staged(Fixture.originalBody)
        do {
            _ = try await fixture.pipeline(Self.recuttingWorker()).prepareAgain(
                candidate: target, stage: { stagedCancel }, policy: coherePolicy, mayReplace: { false }
            )
            Issue.record("expected cancelled Cohere Prepare Again to throw CancellationError")
        } catch is CancellationError {}
        let afterCancel = try #require(try await fixture.store.readyRevision(for: fixture.episodeID))
        #expect(afterCancel.revision.revisionID == published.revision.revisionID)
        #expect(try Data(contentsOf: afterCancel.mediaURL) == originalBytes)
        #expect(try await fixture.store.transcript(
            for: fixture.episodeID, revisionID: published.revision.revisionID
        )?.cues == originalCues)

        // 3. Explicit Cohere preparation sends `cohere-transcribe-2.0-q4` to both stages.
        let cohereFixture = try await Fixture(labelled: true)
        defer { cohereFixture.remove() }
        let cohereWorker = WorkerStub(response: Fixture.cuttingStubResponse(), writesCutAudio: Fixture.cuttingAudio)
        _ = try await cohereFixture.pipeline(cohereWorker).prepare(
            episodeID: cohereFixture.episodeID, policy: coherePolicy
        )
        let requests = try await cohereWorker.allRequests().map {
            try #require(try JSONSerialization.jsonObject(with: $0) as? [String: Any])
        }
        #expect(requests.map { $0["adStage"] as? String } == ["transcript", "cut"])
        #expect(requests.map { $0["alignedTranscriptModel"] as? String }
            == ["cohere-transcribe-2.0-q4", "cohere-transcribe-2.0-q4"])
    }
}
