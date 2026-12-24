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

// MARK: - Cloud reconcile questions

/// One question the app asks the worker about a Cloud job it cannot see (`cloud-reconcile`).
public struct PodcastCloudReconcileRequest: Equatable, Sendable {
    public enum Mode: String, Sendable {
        /// List the job's executions and look for the request ID in their args.
        case findExecution
        /// Download a paid result, validate it against this audio and save it. No upload, no execute.
        case reuseRequestID
    }

    public let mode: Mode
    public let requestID: String
    /// When the job started, so an execution created before it never makes the answer unknown.
    public let startedAt: Date?
    /// For `reuseRequestID`: the episode's source hash and downloaded audio.
    public let sourceHash: String?
    public let audioURL: URL?
    public let cloud: PodcastCloudTranscriptionConfig

    public init(
        mode: Mode, requestID: String, startedAt: Date? = nil, sourceHash: String? = nil,
        audioURL: URL? = nil, cloud: PodcastCloudTranscriptionConfig
    ) {
        self.mode = mode
        self.requestID = requestID
        self.startedAt = startedAt
        self.sourceHash = sourceHash
        self.audioURL = audioURL
        self.cloud = cloud
    }
}

/// The worker's answer to a `PodcastCloudReconcileRequest`. Anything the app cannot read is
/// `unknown` or `failed`, and neither ever releases a reservation.
public enum PodcastCloudReconcileAnswer: Equatable, Sendable {
    case found(executionName: String)
    /// No execution carries the request ID: the submit never reached Cloud Run.
    case absent
    case unknown
    /// The paid result is in the transcript store now.
    case saved
    /// The result object is gone (the bucket's lifecycle removed it).
    case resultMissing
    /// The result can never validate for this audio and image.
    case resultUnusable
    /// The audio could not be decoded again. Never a Cloud fault.
    case decodeFailed
    case failed

    public static func parse(_ data: Data) -> PodcastCloudReconcileAnswer {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failed }
        if object["ok"] as? Bool != true {
            return object["code"] as? String == "audio-decode-failed" ? .decodeFailed : .failed
        }
        switch object["outcome"] as? String {
        case "found":
            guard let name = object["executionName"] as? String,
                  name.wholeMatch(of: #/[a-z][a-z0-9-]{0,62}/#) != nil else { return .unknown }
            return .found(executionName: name)
        case "absent": return .absent
        case "unknown": return .unknown
        case "saved": return .saved
        case "missing": return .resultMissing
        case "unusable": return .resultUnusable
        default: return .failed
        }
    }
}

extension PodcastPreparationPipeline {
    /// The `cloud-reconcile` worker request for one question.
    static func cloudReconcileRequest(_ question: PodcastCloudReconcileRequest, workDirectory: URL) throws -> Data {
        var request: [String: Any] = [
            "protocolVersion": 2,
            "operation": "cloud-reconcile",
            "mode": question.mode.rawValue,
            "requestID": question.requestID,
            "workDir": workDirectory.path,
            "cloudTranscript": question.cloud.cloudTranscriptRequest,
        ]
        if let startedAt = question.startedAt { request["startedAt"] = startedAt.timeIntervalSince1970 }
        if let sourceHash = question.sourceHash { request["sourceHash"] = sourceHash }
        if let audioURL = question.audioURL { request["audioPath"] = audioURL.path }
        return try JSONSerialization.data(withJSONObject: request)
    }

    /// Asks the worker one question about a Cloud job, through the same runner a preparation uses.
    /// A worker that cannot start or answers badly is `.failed`, which never releases a reservation.
    public func askCloudWorker(_ question: PodcastCloudReconcileRequest) async -> PodcastCloudReconcileAnswer {
        guard let request = try? Self.cloudReconcileRequest(question, workDirectory: workDirectory) else { return .failed }
        do {
            return PodcastCloudReconcileAnswer.parse(try await runner.run(request: request, onProgress: { _ in }))
        } catch {
            return .failed
        }
    }

    // MARK: - Cloud prepare request

    private static let maximumCloudTitleScalars = 4_096
    private static let maximumCloudNotesScalars = 32_768
    private static let maximumCloudSpellingNotesScalars = 16_384
    private static let maximumCloudTokenBudget = 10_000_000
    /// Input tokens reserved and allowed per audio second for one Gemini request.
    /// Measured live: 8 for a calm 32-minute show and 11.3 for a 164-minute
    /// conversation. A denser three-hour one is estimated at 12.
    public static let cloudTokensPerAudioSecond = 16.0
    private static let maximumCloudAddressBytes = 4_096

    /// Builds the allowlisted Cloud prepare request document and the resolved policy
    /// snapshot (carrying its request mark) to store on the pending ticket before start.
    public func cloudRequest(
        episodeID: ItemID, requestID: String, policy: PodcastPreparationPolicySnapshot,
        audioSeconds: Double, cloudConsent: Bool
    ) async throws -> PodcastCloudPrepareStart {
        try await store.requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        try Self.requireCurrentTranscriptionRevision(policy)
        let cloud = try Self.requireCloudTranscription(policy)
        guard PodcastCloudRequestMark.isLowercaseUUID(requestID),
              audioSeconds.isFinite, audioSeconds > 0 else {
            throw PodcastCloudSaveError.malformed
        }
        let budgetValue = (audioSeconds * Self.cloudTokensPerAudioSecond).rounded(.up)
        guard budgetValue.isFinite, budgetValue >= 1,
              budgetValue <= Double(Self.maximumCloudTokenBudget) else {
            throw PodcastCloudSaveError.malformed
        }
        guard let episode = try await store.podcastEpisode(for: episodeID) else {
            throw PodcastDownloadCoordinatorError.episodeNotFound
        }
        let address = episode.enclosureURL.absoluteString
        guard PodcastDownloadCoordinator.isHTTPS(episode.enclosureURL),
              !address.isEmpty, address.utf8.count <= Self.maximumCloudAddressBytes,
              address.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7f }) else {
            throw PodcastDownloadCoordinatorError.invalidURL
        }

        let adFinding = cloudAdFindingMark(episode: episode, policy: policy, cloudConsent: cloudConsent)
        let spelling = cloudSpellingMark(cloudConsent: cloudConsent)
        let mark = PodcastCloudRequestMark(requestID: requestID, adFinding: adFinding, spelling: spelling)

        let boundedTitle = Self.boundedCloudText(episode.title, maximumScalars: Self.maximumCloudTitleScalars)
        var options: [String: Any] = ["episodeTitle": boundedTitle]
        if let notes = episode.notes {
            options["episodeNotes"] = Self.boundedCloudText(notes, maximumScalars: Self.maximumCloudNotesScalars)
        }
        if adFinding == .requested {
            let showTitle = (try? await store.podcastFeed(for: episode.feedID))?.title ?? ""
            let boundedShow = Self.boundedCloudText(showTitle, maximumScalars: Self.maximumCloudTitleScalars)
            options["adPromptHeader"] = EpisodeLabeller.promptHeader(showTitle: boundedShow)
            options["labellerPromptVersion"] = EpisodeLabeller.promptVersion
        }
        if spelling == .requested {
            options["spellingPromptHeader"] = TranscriptCorrection.promptHeader(
                episodeTitle: boundedTitle,
                // The header must end in its transcript marker, so bound the input:
                // the job refuses a header over 32,768 code points.
                showNotes: episode.notes.map {
                    Self.boundedCloudText($0, maximumScalars: Self.maximumCloudSpellingNotesScalars)
                })
        }
        if policy.removeSelfPromotion { options["removeSelfPromotion"] = true }
        if policy.evenOutVoiceLoudness, adFinding == .requested || adFinding == .adRemovalOff {
            options["evenOutVoiceLoudness"] = true
        }

        let document: [String: Any] = [
            "schema": 1, "enclosureAddress": address, "audioSeconds": audioSeconds,
            "tokenBudget": Int(budgetValue), "options": options,
        ]
        let prepareRequest = try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
        let modelRequests = (adFinding == .requested ? 1 : 0) + (spelling == .requested ? 2 : 0)
        return PodcastCloudPrepareStart(
            requestID: requestID, policy: policy.withCloudRequest(mark),
            prepareRequest: prepareRequest, modelRequests: modelRequests, cloud: cloud)
    }

    private func cloudAdFindingMark(
        episode: PodcastEpisode, policy: PodcastPreparationPolicySnapshot, cloudConsent: Bool
    ) -> PodcastCloudRequestMark.AdFinding {
        let input = RemoteLabellingInput(feedID: episode.feedID.rawValue, removeAds: policy.removeAds)
        let context = labelling.map {
            RemoteLabellingContext(
                switchOn: $0.preferences.isEnabled, hasKey: true,
                confirmedFeedIDs: Set($0.preferences.confirmedFeedIDs),
                adFreeFeedIDs: Set($0.preferences.adFreeFeedIDs), dailyCapReached: false)
        } ?? RemoteLabellingContext(
            switchOn: false, hasKey: true, confirmedFeedIDs: [], adFreeFeedIDs: [], dailyCapReached: false)
        switch RemoteLabellingPolicy.route(for: input, context: context) {
        case .notSent(.adRemovalOff): return .adRemovalOff
        case .notSent(.switchOff): return .switchOff
        case .notSent(.notConfirmed): return .notConfirmed
        case .notSent(.noKey), .notSent(.dailyCapReached): return .switchOff
        case .remote: return cloudConsent ? .requested : .cloudNotConfirmed
        }
    }

    private func cloudSpellingMark(cloudConsent: Bool) -> PodcastCloudRequestMark.Spelling {
        switch correctionDestinationSelection(requireProviderKey: false) {
        case .disabled: return .off
        case .skipped: return .skipped
        case .local: return .local
        case .provider: return cloudConsent ? .requested : .skipped
        }
    }

    private static func boundedCloudText(_ value: String, maximumScalars: Int) -> String {
        guard value.unicodeScalars.count > maximumScalars else { return value }
        var result = ""
        var count = 0
        for character in value {
            let next = count + character.unicodeScalars.count
            if next > maximumScalars { break }
            result.append(character)
            count = next
        }
        return result
    }
}
