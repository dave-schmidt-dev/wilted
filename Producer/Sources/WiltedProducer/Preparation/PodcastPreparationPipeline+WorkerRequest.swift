import Foundation
import WiltedDomain

extension PodcastPreparationPipeline {
    /// The worker request fields for one source file.
    func workerRequestFields(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> [String: Any] {
        // Every worker call re-checks the revision recorded at admission, so a job that
        // waited across an upgrade that moved the pin never reaches the worker or labeller.
        try Self.requireCurrentTranscriptionRevision(policy)
        var request: [String: Any] = [
            "protocolVersion": 2,
            "feedID": episode.feedID.rawValue,
            "episodeID": episode.itemID.rawValue,
            "audioPath": audioURL.path,
            "outputPath": preparedURL.path,
            "workDir": workDirectory.path,
            "transcriptPolicy": policy.transcriptPolicy.rawValue,
            "removeAds": policy.removeAds,
            "allowSpeechToText": policy.transcriptPolicy != .noLocalSTT,
            "sourceHash": sourceHash,
            // The snapshot's model, not today's preference: the transcript and
            // cut stages of one preparation must name the same precision.
            "alignedTranscriptModel": policy.alignedTranscriptModel,
        ]
        if let revision = policy.transcriptionModelRevision {
            request["alignedTranscriptModelRevision"] = revision
        }
        if policy.transcriptionModel == .cloud {
            let cloud = try Self.requireCloudTranscription(policy)
            request["cloudTranscript"] = cloud.cloudTranscriptRequest
        }
        // The worker echoes this back into the result it stores. Sending
        // the sentinel would persist it one layer further out.
        if let fingerprint = Self.semanticFingerprintResolution {
            request["pipelineFingerprint"] = fingerprint
        }
        // Sent only when on, so every other feed's request is unchanged.
        if policy.removeSelfPromotion { request["removeSelfPromotion"] = true }
        if policy.evenOutVoiceLoudness { request["evenOutVoiceLoudness"] = true }
        if !policy.removeAds, policy.transcriptPolicy != .alwaysTranscribe,
           let published = await fetchPublishedTranscript(for: episode, onStatus: onStatus) {
            request["publishedTranscript"] = published
        }
        // The feed's show notes name the hosts, guests, stories, products,
        // and sponsors: the worker's glossary for the words speech-to-text
        // got wrong.
        if let notes = episode.notes {
            request["episodeNotes"] = notes
        }
        request["episodeTitle"] = episode.title
        return request
    }

    /// Refuses a snapshot whose admitted Cohere revision is not the pin this build serves,
    /// or whose Cloud job configuration or image digest no longer matches.
    static func requireCurrentTranscriptionRevision(_ policy: PodcastPreparationPolicySnapshot) throws {
        // A saved job naming a model this build does not know was written by a newer build. It is
        // never read as Parakeet: it fails here, before any cache read or worker start.
        if policy.unrecognizedTranscriptionModel != nil {
            throw PodcastPreparationError.workerFailed(
                code: "transcription-model-unsupported",
                message: "This episode was queued with a speech model this version of Wilted does not have. "
                    + "Update Wilted, or use Prepare Again to transcribe it with the current model.")
        }
        if policy.transcriptionModel == .cloud {
            guard policy.transcriptionRevisionIsCurrent else {
                throw PodcastPreparationError.workerFailed(
                    code: "cloud-transcription-unavailable",
                    message: "Google Cloud transcription is not set up for this episode. "
                        + "Run \(PodcastCloudTranscriptionConfig.setupCommand), or use Prepare Again.")
            }
            return
        }
        guard policy.transcriptionRevisionIsCurrent else {
            throw PodcastPreparationError.workerFailed(
                code: "cohere-revision-changed",
                message: "Cohere 2B Q4 was updated after this episode was queued. "
                    + "Use Prepare Again to transcribe it with the current model.")
        }
    }

    /// The admitted Cloud configuration, or a typed failure before any worker call.
    static func requireCloudTranscription(
        _ policy: PodcastPreparationPolicySnapshot
    ) throws -> PodcastCloudTranscriptionConfig {
        guard policy.transcriptionModel == .cloud,
              let revision = policy.transcriptionModelRevision,
              let cloud = policy.cloudTranscription,
              cloud.matchesAdmitted(revision: revision) else {
            throw PodcastPreparationError.workerFailed(
                code: "cloud-transcription-unavailable",
                message: "Google Cloud transcription is not set up for this episode. "
                    + "Run \(PodcastCloudTranscriptionConfig.setupCommand), or use Prepare Again.")
        }
        return cloud
    }

    /// The worker request for one source file, serialized.
    func workerRequest(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> Data {
        try JSONSerialization.data(withJSONObject: try await workerRequestFields(
            episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
            policy: policy,
            onStatus: onStatus))
    }
}
