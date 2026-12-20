import Foundation
import Testing
@testable import WiltedProducer

/// Queued work picks up the Transcription setting when it starts running:
/// only the transcription fields change, every other choice is kept, and an
/// unknown-model snapshot is never laundered into a runnable one.
@Suite("Podcast preparation policy resolved at run start")
struct PodcastPreparationPolicyResolveTests {
    private func withCloudConfig<T>(
        _ body: (PodcastCloudTranscriptionConfig) throws -> T
    ) throws -> T {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wilted-policy-resolve-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try body(try PodcastPreparationPipelineTests.writeCloudConfig(in: directory))
    }

    @Test func cohereQueuedJobResolvesToCloudUnderACloudSetting() throws {
        try withCloudConfig { config in
            let queued = PodcastPreparationPolicySnapshot(
                transcriptPolicy: .alwaysTranscribe, transcriptionModel: .cohere2BQ4,
                removeAds: true, removeSelfPromotion: true, evenOutVoiceLoudness: true)
            let resolved = queued.resolvedForRun(
                transcriptionModel: .cloud, precision: .sixteenBit, cloudTranscription: config)
            #expect(resolved.transcriptionModel == .cloud)
            #expect(resolved.transcriptionModelRevision == config.imageDigest)
            #expect(resolved.cloudTranscription == config)
            #expect(resolved.transcriptionRevisionIsCurrent)
            #expect(resolved.removeAds)
            #expect(resolved.evenOutVoiceLoudness)
            #expect(resolved.removeSelfPromotion)
            #expect(resolved.transcriptPolicy == .alwaysTranscribe)
            // The queued value itself is untouched.
            #expect(queued.transcriptionModel == .cohere2BQ4)
        }
    }

    @Test func cloudQueuedJobResolvesToALocalSettingWithNoCloudConfigOrRevision() throws {
        try withCloudConfig { config in
            let queued = PodcastPreparationPolicySnapshot(
                transcriptPolicy: .bestAvailable, transcriptionModel: .cloud,
                cloudTranscription: config, removeAds: false, evenOutVoiceLoudness: true)
            #expect(queued.transcriptionModelRevision == config.imageDigest)

            // A Cloud config passed in is ignored for a local model.
            let parakeet = queued.resolvedForRun(
                transcriptionModel: .parakeet, precision: .eightBit, cloudTranscription: config)
            #expect(parakeet.transcriptionModel == .parakeet)
            #expect(parakeet.transcriptionPrecision == .eightBit)
            #expect(parakeet.cloudTranscription == nil)
            #expect(parakeet.transcriptionModelRevision == nil)
            #expect(parakeet.transcriptionRevisionIsCurrent)
            #expect(!parakeet.removeAds)
            #expect(parakeet.evenOutVoiceLoudness)

            let cohere = queued.resolvedForRun(
                transcriptionModel: .cohere2BQ4, precision: .sixteenBit, cloudTranscription: nil)
            #expect(cohere.transcriptionModel == .cohere2BQ4)
            #expect(cohere.cloudTranscription == nil)
            #expect(cohere.transcriptionModelRevision == PodcastTranscriptionModel.cohere2BQ4Revision)
            #expect(cohere.transcriptionRevisionIsCurrent)
        }
    }

    @Test func cloudWithoutConfigStaysCloudAndFailsClosed() throws {
        let queued = PodcastPreparationPolicySnapshot(transcriptPolicy: .bestAvailable, removeAds: true)
        let resolved = queued.resolvedForRun(
            transcriptionModel: .cloud, precision: .sixteenBit, cloudTranscription: nil)
        #expect(resolved.transcriptionModel == .cloud)
        #expect(resolved.cloudTranscription == nil)
        #expect(resolved.transcriptionModelRevision == nil)
        #expect(!resolved.transcriptionRevisionIsCurrent)
        #expect(throws: PodcastPreparationError.self) {
            try PodcastPreparationPipeline.requireCurrentTranscriptionRevision(resolved)
        }
    }

    @Test func unrecognizedModelMarkerIsReturnedUnchanged() throws {
        let unknown = try JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: Data(
            #"{"transcriptPolicy":"bestAvailable","transcriptionModel":"future-model","removeAds":true}"#.utf8))
        try withCloudConfig { config in
            for model in PodcastTranscriptionModel.allCases {
                let resolved = unknown.resolvedForRun(
                    transcriptionModel: model, precision: .sixteenBit, cloudTranscription: config)
                #expect(resolved == unknown)
                #expect(resolved.unrecognizedTranscriptionModel == "future-model")
                #expect(!resolved.transcriptionRevisionIsCurrent)
                do {
                    try PodcastPreparationPipeline.requireCurrentTranscriptionRevision(resolved)
                    Issue.record("an unknown model snapshot must fail before any worker call")
                } catch PodcastPreparationError.workerFailed(let code, _) {
                    #expect(code == "transcription-model-unsupported")
                }
            }
        }
    }
}
