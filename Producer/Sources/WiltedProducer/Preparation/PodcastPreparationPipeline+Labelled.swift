import CryptoKit
import Foundation
import WiltedDomain

/// Sends one labelling request. The shape is exactly ``LabellerClient``'s `send`,
/// so the real client conforms with an empty extension and tests can stub it.
public protocol LabellerSending: Sendable {
    /// Performs one labelling request. `onRequestStarted` fires exactly once,
    /// immediately before the provider request starts, including for calls that
    /// then fail.
    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse
}

/// The real client already has exactly this shape.
extension LabellerClient: LabellerSending {}

/// Preferences, counter, key store and sender the pipeline uses for online labelling.
public struct PodcastLabellingServices: Sendable {
    public let preferences: AdLabellerPreferences
    public let counter: LabellerRequestCounter
    public let keyStore: any LabellerKeyStoring
    public let sender: any LabellerSending
    /// Optional provider-bound sender factory for isolated correction tests and hosts.
    public let transcriptCorrectionSenderFactory: PodcastTranscriptCorrectionSenderFactory?

    public init(
        preferences: AdLabellerPreferences,
        counter: LabellerRequestCounter,
        keyStore: any LabellerKeyStoring,
        sender: any LabellerSending,
        transcriptCorrectionSenderFactory: PodcastTranscriptCorrectionSenderFactory? = nil
    ) {
        self.preferences = preferences
        self.counter = counter
        self.keyStore = keyStore
        self.sender = sender
        self.transcriptCorrectionSenderFactory = transcriptCorrectionSenderFactory
    }
}

/// Provenance folded into ``PodcastPreparationPipeline/policyDigest(_:labelled:)`` for a remote cut.
public struct LabelledRunProvenance: Equatable, Sendable {
    /// Always ``remote`` for an outcome produced on the labelled path.
    public let route: String
    public let modelID: String
    public let level: String
    public let promptVersion: String
    /// The provider choice; defaults to `unknown` when decoding older records or not provided.
    public let provider: String

    public init(route: String, modelID: String, level: String, promptVersion: String, provider: String = "unknown") {
        self.route = route
        self.modelID = modelID
        self.level = level
        self.promptVersion = promptVersion
        self.provider = provider
    }
}

extension PodcastPreparationPipeline {
    /// The worker's typed error when the aligned transcript no longer matches the labelled cues.
    static let labelledCuesMismatchCode = "labelled-cues-mismatch"

    /// Decoded worker payload plus labelled provenance when the remote route ran.
    struct PreparationWorkerRun: Sendable {
        var payload: WorkerPayload
        var labelledProvenance: LabelledRunProvenance?
    }

    /// Where an episode that qualifies for online labelling goes first.
    enum LabelledRouting: Sendable {
        /// Transcript, one labelling request, cut.
        case remote
        /// The day's request cap is reached: no request is sent, and the episode waits or stops.
        case dailyCap
    }

    /// The one routing decision an attempt makes: its journalled digest and its
    /// run both read this value, so a setting changed mid-run cannot split them.
    /// With neither `routing` nor `notSent` set, ad removal is off for this episode.
    struct LabelledAttemptRoute: Sendable {
        /// Remote or daily cap: the labelled path.
        var routing: LabelledRouting?
        /// Model, level and prompt version the labelled path will use; nil off that path.
        var provenance: LabelledRunProvenance?
        /// Ad removal is on but the episode is not sent: its original is kept, with this reason.
        var notSent: RemoteLabellingNotSent?
    }

    /// The gate's three outcomes.
    enum LabellingGate: Equatable, Sendable {
        /// Remote or daily cap: transcript, label, cut (or the daily cap's wait or stop).
        case labelled(LabelledRouting)
        /// Ad removal off or an ad-free feed: one plain worker call, nothing sent, no warning.
        case adRemovalOff
        /// Ad removal on, but the episode is never sent: the whole original, with the reason.
        case notSent(RemoteLabellingNotSent)
    }

    /// Shared by ``prepare`` and ``prepareAgain``: the plain path, the not-sent path, or
    /// transcript → label → cut. No path asks the worker to remove ads without a labelled stage.
    ///
    /// `route` is the attempt's ``labelledAttemptRoute(episode:policy:)``.
    /// `deferral` names the running generation a labelled failure may park; nil
    /// (``prepareAgain``, or a run with no attempt) never defers.
    func runPreparationWorker(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot, route: LabelledAttemptRoute,
        deferral: LabelledDeferralContext?, correctionAttempt: TranscriptCorrectionAttempt,
        allowsCorrectionOverlap: Bool,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> PreparationWorkerRun {
        let run = try await dispatchPreparationWorker(
            episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
            policy: policy, route: route, deferral: deferral,
            correctionAttempt: correctionAttempt, allowsCorrectionOverlap: allowsCorrectionOverlap,
            onStatus: onStatus)
        // The one place a Cohere result is checked for lost cues, on every route. The worker
        // already refuses a cue Swift would drop; this refuses to commit one if it ever did, so a
        // Prepare Again can never replace a complete transcript with an incomplete one.
        if policy.transcriptionModel == .cohere2BQ4, run.payload.droppedCueCount > 0 {
            throw PodcastPreparationError.workerFailed(
                code: "cohere-untimed-transcript",
                message: "\(run.payload.droppedCueCount) transcript cues could not be stored, so nothing was changed.")
        }
        return run
    }

    private func dispatchPreparationWorker(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot, route: LabelledAttemptRoute,
        deferral: LabelledDeferralContext?, correctionAttempt: TranscriptCorrectionAttempt,
        allowsCorrectionOverlap: Bool,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> PreparationWorkerRun {
        // The one validation point: an admitted Cohere snapshot (model plus a revision equal to the
        // pin) is checked before ANY stage policy is derived from it, on every route (labelled,
        // not-sent, ad removal off, Prepare Again, resume), before saved cues or the worker are read.
        do { try Self.requireCurrentTranscriptionRevision(policy) } catch {
            if let deferral { removeCueFile(for: deferral) }
            throw error
        }
        if let notSent = route.notSent {
            onStatus(PodcastPreparationProgress(
                stage: "ads.not-sent", detail: notSent.sentence,
                evidence: try? PreparationEvidence(kind: notSent.kind, fields: [:])))
            let payload = try await keepWholeOriginal(
                outcome: "disabled", warning: notSent.warning,
                episode: episode, audioURL: audioURL, preparedURL: preparedURL,
                sourceHash: sourceHash, policy: policy, onStatus: onStatus)
            return PreparationWorkerRun(payload: payload, labelledProvenance: nil)
        }
        if let services = labelling, let routing = route.routing, let provenance = route.provenance {
            return try await runLabelledPreparation(
                episode: episode, audioURL: audioURL, preparedURL: preparedURL,
                sourceHash: sourceHash, policy: policy,
                services: services, routing: routing, provenance: provenance,
                deferral: deferral, correctionAttempt: correctionAttempt,
                allowsCorrectionOverlap: allowsCorrectionOverlap, onStatus: onStatus)
        }
        // Ad removal is off for this episode. An ad-free feed admitted with ad removal on
        // still asks the worker for nothing: only a labelled stage may remove ads.
        let request = try await workerRequest(
            episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
            policy: Self.adRemovalOff(policy),
            onStatus: onStatus)
        let response = try await runner.run(request: request, onProgress: onStatus)
        return PreparationWorkerRun(payload: try Self.decode(response), labelledProvenance: nil)
    }

    /// Pure gate shared with ``LabelledPolicyDigestInForce``.
    static func labellingGate(input: RemoteLabellingInput, context: RemoteLabellingContext) -> LabellingGate {
        switch RemoteLabellingPolicy.route(for: input, context: context) {
        case .remote: return .labelled(.remote)
        case .notSent(.dailyCapReached): return .labelled(.dailyCap)
        case .notSent(let reason):
            // Every other not-sent reason but ad removal off is a not-sent reason.
            guard let notSent = RemoteLabellingNotSent(reason) else { return .adRemovalOff }
            return .notSent(notSent)
        }
    }

    /// The gate's context when the app set up no labelling services: the switch reads as off.
    static let labellingNotSetUp = RemoteLabellingContext(
        switchOn: false, hasKey: false, confirmedFeedIDs: [], adFreeFeedIDs: [], dailyCapReached: false)

    /// A warning fallback must retain the source bytes, including their original level.
    static func adRemovalOff(
        _ policy: PodcastPreparationPolicySnapshot, keepingOriginal: Bool = false
    ) -> PodcastPreparationPolicySnapshot {
        PodcastPreparationPolicySnapshot(
            transcriptPolicy: policy.transcriptPolicy,
            transcriptionModel: policy.transcriptionModel,
            transcriptionPrecision: policy.transcriptionPrecision,
            transcriptionModelRevision: policy.transcriptionModelRevision,
            cloudTranscription: policy.cloudTranscription,
            removeAds: false,
            removeSelfPromotion: policy.removeSelfPromotion,
            evenOutVoiceLoudness: policy.evenOutVoiceLoudness && !keepingOriginal)
    }

    /// Provenance folded into a labelled outcome; shared so digest-in-force cannot drift.
    static func labelledRunProvenance(preferences: AdLabellerPreferences) -> LabelledRunProvenance {
        LabelledRunProvenance(
            route: "remote",
            modelID: preferences.modelID,
            level: preferences.level,
            promptVersion: EpisodeLabeller.promptVersion,
            provider: preferences.provider.rawValue
        )
    }

    /// Evaluates the gate once for an attempt and fixes the provenance it will run under.
    /// Without labelling services the switch reads as off, so nothing can enter the labelled path.
    func labelledAttemptRoute(
        episode: PodcastEpisode,
        policy: PodcastPreparationPolicySnapshot
    ) async -> LabelledAttemptRoute {
        let input = RemoteLabellingInput(feedID: episode.feedID.rawValue, removeAds: policy.removeAds)
        let context = labelling.map {
            RemoteLabellingContext(preferences: $0.preferences, hasKey: $0.keyStore.hasKey(), counter: $0.counter)
        } ?? Self.labellingNotSetUp
        switch Self.labellingGate(input: input, context: context) {
        case .labelled(let routing):
            return LabelledAttemptRoute(
                routing: routing, provenance: labelling.map { Self.labelledRunProvenance(preferences: $0.preferences) })
        case .adRemovalOff:
            return LabelledAttemptRoute()
        case .notSent(let reason):
            return LabelledAttemptRoute(notSent: reason)
        }
    }

    private func runLabelledPreparation(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot, services: PodcastLabellingServices,
        routing: LabelledRouting, provenance: LabelledRunProvenance,
        deferral: LabelledDeferralContext?, correctionAttempt: TranscriptCorrectionAttempt,
        allowsCorrectionOverlap: Bool,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> PreparationWorkerRun {
        let feedTitle = (try? await store.podcastFeed(for: episode.feedID))?.title ?? ""
        var cached: LabelledTranscript?
        if let deferral {
            removeStaleCueFiles(for: deferral)
            cached = loadCueFile(for: deferral, policy: policy)
        }
        func original(_ reason: String, outcome: String = "uncertain") async throws -> PreparationWorkerRun {
            do {
                let payload = try await wholeOriginal(
                    reason: reason, outcome: outcome,
                    episode: episode, audioURL: audioURL, preparedURL: preparedURL,
                    sourceHash: sourceHash, policy: policy, onStatus: onStatus)
                return PreparationWorkerRun(payload: payload, labelledProvenance: provenance)
            } catch {
                // Only a cap stop before the labelled loop can still be preflight.
                // The scheduled caller checks the generation when it parks the ticket.
                if (error as? PodcastPreparationError) == .workerStartupInterrupted,
                   routing == .dailyCap, cached == nil, let deferral,
                   let ticket = try? await store.workTicket(
                      kind: .podcastPreparation, subjectID: deferral.episodeID.rawValue),
                   ticket.requestSequence == deferral.attempt.requestSequence,
                   ticket.attemptCount == deferral.attempt.attemptCount,
                   ticket.state == .running, (ticket.deferralCount ?? 0) == 0 {
                    throw error
                }
                throw Self.terminalAfterLabelling(error)
            }
        }
        do {
            let run: PreparationWorkerRun
            if routing == .dailyCap {
                let reason = try await settleLabellerHold(
                    .dailyCap, transcript: nil, policy: policy, deferral: deferral, services: services, onStatus: onStatus)
                run = try await original(stopLabelledPath(reason, onStatus: onStatus), outcome: "disabled")
            } else {
                run = try await labelledLoop(
                    episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
                    policy: policy, services: services, feedTitle: feedTitle,
                    provenance: provenance, deferral: deferral, cached: cached, original: original,
                    correctionAttempt: correctionAttempt,
                    allowsCorrectionOverlap: allowsCorrectionOverlap && deferral == nil,
                    onStatus: onStatus)
            }
            if let deferral { removeCueFile(for: deferral) }
            return run
        } catch let waiting as PodcastPreparationError where waiting.isLabellerWaiting {
            throw waiting
        } catch {
            if let deferral { removeCueFile(for: deferral) }
            throw error
        }
    }

    private func labelledLoop(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot, services: PodcastLabellingServices,
        feedTitle: String, provenance: LabelledRunProvenance, deferral: LabelledDeferralContext?,
        cached: LabelledTranscript?, original: (String, String) async throws -> PreparationWorkerRun,
        correctionAttempt: TranscriptCorrectionAttempt, allowsCorrectionOverlap: Bool,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> PreparationWorkerRun {
        var cached = cached
        var mismatchRestarts = 0
        while true {
            do {
                let payload = try await labelledAttempt(
                    episode: episode, audioURL: audioURL, preparedURL: preparedURL,
                    sourceHash: sourceHash, policy: policy,
                    services: services, feedTitle: feedTitle, provenance: provenance, cached: cached,
                    correctionAttempt: correctionAttempt, allowsCorrectionOverlap: allowsCorrectionOverlap,
                    onStatus: onStatus)
                return PreparationWorkerRun(payload: payload, labelledProvenance: provenance)
            } catch let failed as LabelledAttemptFailure {
                let reason = try await settleLabellerHold(
                    .failure(failed.failure), transcript: failed.transcript, policy: policy, deferral: deferral,
                    services: services, onStatus: onStatus)
                let outcome: String
                switch reason {
                case .dailyCap, .commandLineToolUnavailable, .toolsNotDisableable:
                    outcome = "disabled"
                default:
                    outcome = "uncertain"
                }
                return try await original(stopLabelledPath(reason, onStatus: onStatus), outcome)
            } catch let error as PodcastPreparationError {
                guard case .workerFailed(let code, _) = error, code == Self.labelledCuesMismatchCode else {
                    if mismatchRestarts > 0 || cached != nil { throw Self.terminalAfterLabelling(error) }
                    throw error
                }
                // A reused cue list that no longer matches is dropped with its file.
                cached = nil
                if let deferral { removeCueFile(for: deferral) }
                if mismatchRestarts == 0 {
                    mismatchRestarts = 1
                    continue
                }
                return try await original("labelled cues digest mismatch", "uncertain")
            }
        }
    }

    private func labelledAttempt(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot, services: PodcastLabellingServices,
        feedTitle: String, provenance: LabelledRunProvenance, cached: LabelledTranscript?,
        correctionAttempt: TranscriptCorrectionAttempt, allowsCorrectionOverlap: Bool,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> WorkerPayload {
        let transcript: LabelledTranscript
        if let cached {
            transcript = cached
        } else {
            let stage = try await runTranscriptStage(
                episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
                policy: policy, onStatus: onStatus)
            transcript = try Self.readLabelledTranscript(stage)
        }
        // An eligible retry can wake a day later, after its provider wait
        // budget expired. Do not spend another request in that case.
        if let ticket = try await store.checkBackgroundPreparation(for: episode.itemID),
           let first = ticket.firstDeferredAt,
           now() > first.date.addingTimeInterval(services.preferences.waitLimit) {
            return try await wholeOriginal(
                reason: stopLabelledPath(.waitLimit, onStatus: onStatus), outcome: "uncertain",
                episode: episode, audioURL: audioURL, preparedURL: preparedURL,
                sourceHash: sourceHash, policy: policy, onStatus: onStatus
            )
        }
        let cues = transcript.cues
        if await correctionAttempt.hasStarted() {
            _ = await correctionAttempt.validateInput(cueTexts: cues.map(\.text))
        }
        let episodeProvider = AdLabellerProvider(rawValue: provenance.provider) ?? services.preferences.provider
        onStatus(PodcastPreparationProgress(
            stage: "ads.label.start",
            detail: "\(cues.count) transcript cues",
            evidence: try? PreparationEvidence(kind: "labeller-request", fields: [
                "cueCount": String(cues.count),
                "provider": provenance.provider,
                "modelID": provenance.modelID,
                "level": provenance.level,
                "keyGeneration": String(services.preferences.providerKeyGeneration(for: episodeProvider)),
            ])))
        let reply: LabellerReply
        do {
            let response = try await services.sender.send(
                LabellerRequest(
                    prompt: EpisodeLabeller.prompt(showTitle: feedTitle, cues: cues),
                    modelID: provenance.modelID,
                    reasoningLevel: provenance.level),
                onRequestStarted: { services.counter.record() },
                onProgress: { _ in })
            // The provider answered, so it is not paused whatever the answer says.
            services.preferences.clearProviderPause()
            switch EpisodeLabeller.parse(reply: response.text, cues: cues, duration: transcript.durationSeconds) {
            case .success(let parsed): reply = parsed
            case .failure(let failure): throw LabelledAttemptFailure(failure: failure, transcript: transcript)
            }
        } catch let error as LabelledAttemptFailure {
            throw error
        } catch let error as PodcastPreparationError {
            throw Self.terminalAfterLabelling(error)
        } catch let failure as LabellerFailure {
            throw LabelledAttemptFailure(failure: failure, transcript: transcript)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LabelledAttemptFailure(failure: .temporary, transcript: transcript)
        }
        onStatus(PodcastPreparationProgress(
            stage: "ads.label.complete",
            detail: "\(reply.breaks.count) breaks, \(reply.rejected.count) rejected",
            evidence: try? PreparationEvidence(kind: "labeller-result", fields: [
                "breaks": String(reply.breaks.count),
                "rejected": String(reply.rejected.count),
                "provider": provenance.provider,
                "modelID": provenance.modelID,
                "level": provenance.level,
            ])))
        // Start only after a valid ad reply so a deferred label attempt cannot
        // incur correction charges. Prepare Again starts after its keep decision.
        if allowsCorrectionOverlap {
            try await startTranscriptCorrectionAfterLabel(
                episode: episode, cues: cues, attempt: correctionAttempt, onStatus: onStatus)
        }
        let cutFields = try await workerRequestFields(
            episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
            policy: policy, onStatus: onStatus)
        var cutRequest = cutFields
        cutRequest["adStage"] = "cut"
        cutRequest["removeAds"] = true
        cutRequest["labelledBreaks"] = reply.breaks.map { breakValue -> [String: Any] in
            [
                "start": breakValue.startSeconds,
                "end": breakValue.endSeconds,
                "kind": breakValue.kind.rawValue,
                "label": breakValue.label.rawValue,
                "advertisers": breakValue.advertisers,
            ]
        }
        cutRequest["labellerCuesDigest"] = transcript.digest
        cutRequest["labellerProvider"] = provenance.provider
        cutRequest["labellerModelID"] = provenance.modelID
        cutRequest["labellerLevel"] = provenance.level
        cutRequest["labellerPromptVersion"] = provenance.promptVersion
        let cutData = try JSONSerialization.data(withJSONObject: cutRequest)
        let response: Data
        do {
            response = try await runner.run(request: cutData, onProgress: onStatus)
        } catch {
            throw Self.terminalAfterLabelling(error)
        }
        var payload = try Self.decode(response, evenOutVoiceLoudness: policy.evenOutVoiceLoudness)
        reportLeftInBreaks(
            workerLeftIn: payload.labelledLeftIn, rejected: reply.rejected, cues: cues, onStatus: onStatus)
        payload.adsMayRemain = payload.adsMayRemain || !reply.rejected.isEmpty
        return payload
    }

    /// A child may fail to start after labelling has already done work.
    private static func terminalAfterLabelling(_ error: any Error) -> any Error {
        guard (error as? PodcastPreparationError) == .workerStartupInterrupted else { return error }
        return PodcastPreparationError.workerFailed(
            code: "worker-startup-after-labelling",
            message: "the worker was interrupted while starting the next step")
    }

    private func runTranscriptStage(
        episode: PodcastEpisode, audioURL: URL, preparedURL: URL, sourceHash: String,
        policy: PodcastPreparationPolicySnapshot,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> TranscriptStagePayload {
        var fields = try await workerRequestFields(
            episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
            policy: policy, onStatus: onStatus)
        fields["adStage"] = "transcript"
        let data = try JSONSerialization.data(withJSONObject: fields)
        let response = try await runner.run(request: data, onProgress: onStatus)
        return try Self.decodeTranscriptStage(response)
    }

    /// One more ordinary worker call with ad removal off after the ad check could not finish.
    private func wholeOriginal(
        reason: String, outcome: String, episode: PodcastEpisode, audioURL: URL, preparedURL: URL,
        sourceHash: String, policy: PodcastPreparationPolicySnapshot,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> WorkerPayload {
        let warning = outcome == "uncertain" ? "Some ads may remain: \(reason)" : reason
        let payload = try await keepWholeOriginal(
            outcome: outcome, warning: warning,
            episode: episode, audioURL: audioURL, preparedURL: preparedURL,
            sourceHash: sourceHash, policy: policy, onStatus: onStatus)
        onStatus(PodcastPreparationProgress(
            stage: outcome == "uncertain" ? "ads.uncertain" : "ads.skipped", detail: warning))
        return payload
    }

    /// One ordinary worker call with ad removal off. A warning means the ad check ran but
    /// could not finish. Shared by a labelled stop and an unattempted ad check.
    private func keepWholeOriginal(
        outcome: String, warning: String?, episode: PodcastEpisode, audioURL: URL, preparedURL: URL,
        sourceHash: String, policy: PodcastPreparationPolicySnapshot,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> WorkerPayload {
        let requestPolicy = Self.adRemovalOff(policy, keepingOriginal: outcome == "uncertain" || warning != nil)
        let request = try await workerRequest(
            episode: episode, audioURL: audioURL, preparedURL: preparedURL, sourceHash: sourceHash,
            policy: requestPolicy, onStatus: onStatus)
        var payload = try Self.decode(try await runner.run(request: request, onProgress: onStatus))
        try Self.applyWholeOriginalFallback(
            to: &payload, outcome: outcome, warning: warning,
            keepingOriginal: !requestPolicy.evenOutVoiceLoudness)
        return payload
    }

    /// Rewrites a plain worker payload into an unedited fallback (uncertain or not-sent).
    static func applyWholeOriginalFallback(
        to payload: inout WorkerPayload,
        outcome: String,
        warning: String?,
        keepingOriginal: Bool
    ) throws {
        payload.adRemovalOutcome = outcome
        payload.warning = warning
        payload.adsMayRemain = outcome == "uncertain"
        payload.adSegments = []
        payload.removedSeconds = 0
        payload.silenceTrims = []
        if keepingOriginal {
            payload.audioChanged = false
            payload.keepIntervals = []
            payload.timeline = try PreparationStatus.PreparationTimeline(removed: [], kept: [])
        }
    }

    func reportLeftInBreaks(
        workerLeftIn: [LabelledLeftInBreak],
        rejected: [RejectedBreak],
        cues: [LabellerCue],
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) {
        var ordinal = 0
        func report(start: Double?, end: Double?, reason: String) {
            ordinal += 1
            var fields = ["ordinal": String(ordinal), "reason": reason]
            if let start { fields["startSeconds"] = String(format: "%.3f", start) }
            if let end { fields["endSeconds"] = String(format: "%.3f", end) }
            let clock: (Double) -> String = { seconds in
                guard seconds.isFinite, seconds >= 0, seconds <= 7 * 24 * 60 * 60 else { return "unknown" }
                let total = Int(seconds.rounded())
                return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            }
            let span: String
            if let start, let end {
                span = "\(clock(start))–\(clock(end))"
            } else {
                span = "unknown span"
            }
            onStatus(PodcastPreparationProgress(
                stage: "ads.left-in.\(ordinal)",
                detail: "\(span) · left in · \(reason)",
                evidence: try? PreparationEvidence(kind: "advertisement-left-in", fields: fields)))
        }
        for entry in workerLeftIn {
            report(start: entry.startSeconds, end: entry.endSeconds, reason: entry.reason)
        }
        let cueIndex = Dictionary(cues.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in rejected {
            let start = cueIndex[entry.startSegment]?.start
            let end = cueIndex[entry.endSegment]?.end
            report(start: start, end: end, reason: Self.leftInReason(for: entry.reason))
        }
    }

    static func leftInReason(for reason: RejectedBreakReason) -> String {
        switch reason {
        case .outsideEpisode: "out-of-range"
        case .unknownCueID, .invertedRange, .tooLong, .unknownKindOrLabel: "malformed"
        }
    }

    /// A cue list that fails its digest is a local fault, not a provider failure: it
    /// takes the cue-mismatch path (one restart, then the whole original), never a
    /// provider wait.
    static func decodeLabellerCues(_ data: Data, expectedDigest: String) throws -> [LabellerCue] {
        guard let cues = try? JSONDecoder().decode([LabellerCue].self, from: data),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expectedDigest else {
            throw cueMismatch()
        }
        return cues
    }

    /// The worker's cue file as one verified value, keeping the bytes the digest covers.
    static func readLabelledTranscript(_ stage: TranscriptStagePayload) throws -> LabelledTranscript {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: stage.labellerCuesPath)) else {
            throw cueMismatch()
        }
        return LabelledTranscript(
            cues: try decodeLabellerCues(data, expectedDigest: stage.labellerCuesDigest),
            cuesData: data, digest: stage.labellerCuesDigest, durationSeconds: stage.durationSeconds)
    }

    private static func cueMismatch() -> PodcastPreparationError {
        .workerFailed(code: labelledCuesMismatchCode, message: "cue file does not match labellerCuesDigest")
    }
}
