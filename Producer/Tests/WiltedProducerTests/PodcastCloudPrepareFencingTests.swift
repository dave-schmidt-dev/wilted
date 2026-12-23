import Foundation
import Testing
import WiltedDomain
@testable import WiltedProducer

@Suite("Cloud prepare late results and staleness")
struct PodcastCloudPrepareFencingTests {
    @Test func lateResultForCancelledReplacedOrSkippedRequestIsRefusedAndItsFileRemoved() async throws {
        for change in ["cancelled", "replaced", "skipped"] {
            let harness = try await CloudPrepareHarness()
            defer { harness.remove() }
            let pipeline = harness.pipeline()
            let start = try await pipeline.cloudRequest(
                episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
                policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
            try await harness.issuePendingTicket(policy: start.policy)
            try await harness.withdraw(change, policy: start.policy)

            let audioURL = try harness.writeCollectedAudio()
            await #expect(throws: PodcastCloudSaveError.superseded, "\(change)") {
                _ = try await pipeline.saveCloudResult(
                    episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
                    answer: try harness.collectAnswer(audioURL: audioURL))
            }
            #expect(!FileManager.default.fileExists(atPath: audioURL.path), "\(change)")
            #expect(try await harness.store.readyRevision(for: harness.episodeID) == nil, "\(change)")
        }
    }

    @Test func requestWithdrawnDuringSaveIsRefusedByTheStoreAndTheMovedFileRemoved() async throws {
        for change in ["cancelled", "replaced", "skipped"] {
            let harness = try await CloudPrepareHarness(
                chapterSource: try PodcastChapterSource(
                    url: #require(URL(string: "https://feeds.example.test/chapters.json")),
                    mediaType: PodcastChapterSource.jsonMediaType))
            defer { harness.remove() }
            let policy = try await harness.pipeline().cloudRequest(
                episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
                policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true).policy
            try await harness.issuePendingTicket(policy: policy)
            // The chapter fetch runs after the early ticket check and before the save.
            let pipeline = harness.pipeline(chapterLoader: StaticChapterLoader {
                try await harness.withdraw(change, policy: policy)
                throw URLError(.fileDoesNotExist)
            })
            let audioURL = try harness.writeCollectedAudio()
            await #expect(throws: PodcastCloudSaveError.superseded, "\(change)") {
                _ = try await pipeline.saveCloudResult(
                    episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
                    answer: try harness.collectAnswer(audioURL: audioURL))
            }
            let folder = harness.store.mediaDirectory
                .appendingPathComponent("PodcastAudio", isDirectory: true)
                .appendingPathComponent(harness.episodeID.rawValue, isDirectory: true)
            #expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] == [], "\(change)")
            #expect(!FileManager.default.fileExists(atPath: audioURL.path), "\(change)")
            #expect(try await harness.store.readyRevision(for: harness.episodeID) == nil, "\(change)")
        }
    }

    @Test func refusedResultNeverRemovesAudioThatARecordNames() async throws {
        let harness = try await CloudPrepareHarness()
        defer { harness.remove() }
        let pipeline = harness.pipeline()
        let start = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await harness.issuePendingTicket(policy: start.policy)
        let saved = try await pipeline.saveCloudResult(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: try harness.collectAnswer(audioURL: try harness.writeCollectedAudio()))

        await #expect(throws: PodcastCloudSaveError.superseded) {
            _ = try await pipeline.saveCloudResult(
                episodeID: harness.episodeID, requestID: CloudPrepareHarness.secondRequestID,
                answer: try harness.collectAnswer(
                    requestID: CloudPrepareHarness.secondRequestID, audioURL: saved.mediaURL))
        }
        #expect(FileManager.default.fileExists(atPath: saved.mediaURL.path))
    }

    @Test func savedEpisodeIsNotOfferedAgainWhenOnlyTheMacProviderDiffers() async throws {
        let harness = try await CloudPrepareHarness()
        defer { harness.remove() }
        let pipeline = harness.pipeline()
        let start = try await pipeline.cloudRequest(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            policy: harness.cloudPolicy(), audioSeconds: 12.0, cloudConsent: true)
        try await harness.issuePendingTicket(policy: start.policy)
        // Nothing removed, so the loudness-policy comparison applies as well.
        let audioURL = try harness.writeCollectedAudio(CloudPrepareHarness.sourceBytes)
        let saved = try await pipeline.saveCloudResult(
            episodeID: harness.episodeID, requestID: CloudPrepareHarness.requestID,
            answer: try harness.collectAnswer(
                audioURL: audioURL, outputBytes: CloudPrepareHarness.sourceBytes,
                outputChanged: false, workerReportOutcome: "noAds"))
        let recorded = try #require(try await harness.store.preparationOutcome(
            for: harness.episodeID, revisionID: saved.revision.revisionID)).policyDigest

        let input = RemoteLabellingInput(feedID: harness.feedID.rawValue, removeAds: true)
        let preferences = harness.adPreferences
        func inForce(_ policy: PodcastPreparationPolicySnapshot, hasKey: Bool) throws -> String {
            try #require(LabelledPolicyDigestInForce.digest(
                policy: policy, input: input, preferences: preferences, hasKey: hasKey))
        }
        let cloud = try inForce(harness.cloudPolicy(), hasKey: true)
        let louder = try inForce(harness.cloudPolicy(evenOutVoiceLoudness: true), hasKey: true)
        let offered = try await harness.store.podcastEpisodesToPrepareAgain(
            labelledDigestInForce: { _, _ in cloud },
            preparationPolicyDigestsInForce: { _, _ in (current: cloud, alternateVoiceLevel: louder) })
        #expect(offered.isEmpty)

        // An upload-path episode under Cloud records the Mac provider's digest.
        let upload = PodcastPreparationPipeline.policyDigest(
            harness.cloudPolicy(),
            labelled: PodcastPreparationPipeline.labelledRunProvenance(preferences: preferences))
        #expect(!LabelledPolicyDigestInForce.isStale(recordedDigest: upload, digestInForce: cloud))

        // Without a Mac provider, Prepare Again could not find ads, so neither this
        // episode nor an upload-path episode with no ad finding is offered.
        func policyDigests(_ policy: PodcastPreparationPolicySnapshot) -> String {
            LabelledPolicyDigestInForce.policyDigests(
                policy: policy, input: input, preferences: preferences, hasKey: false)
        }
        #expect(LabelledPolicyDigestInForce.digest(
            policy: harness.cloudPolicy(), input: input, preferences: preferences, hasKey: false) == nil)
        let withoutKey = policyDigests(harness.cloudPolicy())
        let louderWithoutKey = policyDigests(harness.cloudPolicy(evenOutVoiceLoudness: true))
        let offeredWithoutKey = try await harness.store.podcastEpisodesToPrepareAgain(
            labelledDigestInForce: { _, _ in nil },
            preparationPolicyDigestsInForce: { _, _ in
                (current: withoutKey, alternateVoiceLevel: louderWithoutKey)
            })
        #expect(offeredWithoutKey.isEmpty)
        #expect(LabelledPolicyDigestInForce.accepts(
            PodcastPreparationPipeline.policyDigest(harness.cloudPolicy()), digestInForce: withoutKey))

        // With Transcription on this Mac, the google-cloud digest is no longer current.
        let local = PodcastPreparationPolicySnapshot(transcriptPolicy: .alwaysTranscribe, removeAds: true)
        #expect(LabelledPolicyDigestInForce.isStale(
            recordedDigest: recorded, digestInForce: try inForce(local, hasKey: true)))
    }
}
