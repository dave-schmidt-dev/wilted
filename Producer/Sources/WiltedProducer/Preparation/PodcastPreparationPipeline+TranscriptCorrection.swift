import Foundation
import WiltedDomain

/// Builds a sender already bound to the selected transcript-correction provider.
/// Tests inject this closure so correction sends stay distinct from ad finding.
public typealias PodcastTranscriptCorrectionSenderFactory =
    @Sendable (AdLabellerProvider) throws -> any LabellerSending

extension PodcastPreparationPipeline {
    struct TranscriptCorrectionPlan: Sendable {
        let prompt: String
        let setting: TranscriptCorrectionPreferences.Resolved
        let metadata: TranscriptCorrectionAttempt.Metadata
        let sender: (any LabellerSending)?
    }

    enum CorrectionDestinationSelection {
        case disabled
        case skipped(TranscriptCorrectionAttempt.Metadata, String)
        case local(TranscriptCorrectionAttempt.Metadata)
        case provider(TranscriptCorrectionPreferences.Resolved, TranscriptCorrectionAttempt.Metadata)
    }

    private enum TranscriptCorrectionSelection {
        case disabled
        case skipped(TranscriptCorrectionAttempt.Metadata, String)
        case local(TranscriptCorrectionAttempt.Metadata)
        case cloud(TranscriptCorrectionPlan)

        var metadata: TranscriptCorrectionAttempt.Metadata {
            switch self {
            case .disabled:
                return .init(destination: "unavailable", provider: nil, modelID: nil, level: nil)
            case .skipped(let metadata, _), .local(let metadata):
                return metadata
            case .cloud(let plan):
                return plan.metadata
            }
        }
    }

    /// Starts the provider pair only after the ad reply has been validated, so
    /// deferred, rate-limited, and failed ad attempts send no correction request.
    func startTranscriptCorrectionAfterLabel(
        episode: PodcastEpisode,
        cues: [LabellerCue],
        attempt: TranscriptCorrectionAttempt,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws {
        guard Self.correctionInputFits(cues), !(await attempt.hasStarted()) else { return }
        guard case .cloud(let plan) = correctionSelection(
            episode: episode, cues: cues, buildSender: true
        ), let _ = plan.sender else { return }
        try await requireCorrectionAdmission(for: episode.itemID)
        guard case .cloud(let current) = correctionSelection(
            episode: episode, cues: cues, buildSender: false
        ), current.metadata == plan.metadata else { return }
        _ = await attempt.startObservedCloud(
            cueTexts: cues.map(\.text), metadata: plan.metadata,
            first: correctionRequest(plan: plan, episode: episode, episodeID: episode.itemID, cues: cues, onStatus: onStatus),
            second: correctionRequest(plan: plan, episode: episode, episodeID: episode.itemID, cues: cues, onStatus: onStatus))
    }

    /// Runs or joins the one correction attempt after the worker returns.
    /// Correction errors keep the published transcript unchanged.
    func correctTranscriptBeforeCommit(
        _ payload: inout WorkerPayload,
        episode: PodcastEpisode,
        attempt: TranscriptCorrectionAttempt,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws {
        guard !payload.transcriptCorrected else { return }
        let cloudWait = transcriptCorrectionCloudWait
        guard !payload.cues.isEmpty else {
            let hadAttempt = await attempt.hasStarted()
            let result: TranscriptCorrectionAttempt.Outcome?
            if hadAttempt {
                await attempt.cancel()
                result = await attempt.wait(limit: .zero, onStatus: onStatus)
                try Task.checkCancellation()
            } else {
                result = nil
            }
            let selection = correctionSelection(episode: episode, cues: [], buildSender: false)
            if case .disabled = selection { return }
            Self.reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: "The final transcript has no retained cues",
                metadata: result?.metadata ?? selection.metadata,
                requestStarts: result?.requestStarts ?? 0,
                replies: result.map { Self.usableReplies(in: $0) } ?? 0,
                outcome: result)
            return
        }
        let cues = payload.cues.enumerated().map {
            LabellerCue(id: $0.offset, start: $0.element.startSeconds, end: $0.element.endSeconds,
                        text: $0.element.text)
        }
        let cueTexts = cues.map(\.text)
        let hadAttempt = await attempt.hasStarted()
        let selection = correctionSelection(episode: episode, cues: cues, buildSender: !hadAttempt)

        if case .disabled = selection {
            guard hadAttempt else { return }
            await attempt.cancel()
            let result = await attempt.wait(limit: .zero, onStatus: onStatus)
            try Task.checkCancellation()
            payload.transcriptCorrected = true
            Self.reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: "Correction was disabled before results could be applied",
                metadata: result.metadata, requestStarts: result.requestStarts,
                replies: Self.usableReplies(in: result), outcome: result)
            return
        }

        if !Self.correctionInputFits(cues) {
            if hadAttempt {
                await attempt.cancel()
                let result = await attempt.wait(limit: .zero, onStatus: onStatus)
                try Task.checkCancellation()
                payload.transcriptCorrected = true
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: "The retained transcript is too large for correction",
                    metadata: result.metadata ?? selection.metadata, requestStarts: result.requestStarts,
                    replies: Self.usableReplies(in: result), outcome: result)
            } else {
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: "The retained transcript is too large for correction",
                    metadata: selection.metadata, requestStarts: 0, replies: 0)
            }
            return
        }

        switch selection {
        case .disabled:
            return
        case .skipped(let metadata, let reason):
            if hadAttempt {
                await attempt.cancel()
                let result = await attempt.wait(limit: .zero, onStatus: onStatus)
                try Task.checkCancellation()
                payload.transcriptCorrected = true
                let detail = result.end == .staleInput
                    ? "The transcript changed during retry; earlier correction replies were discarded"
                    : reason
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: detail, metadata: result.metadata ?? metadata,
                    requestStarts: result.requestStarts, replies: Self.usableReplies(in: result),
                    outcome: result)
            } else {
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: reason, metadata: metadata, requestStarts: 0, replies: 0)
            }
        case .local(let metadata):
            try await requireCorrectionAdmission(for: episode.itemID)
            if hadAttempt {
                let previous = await attempt.currentMetadata()
                let result: TranscriptCorrectionAttempt.Outcome
                if previous == metadata {
                    result = await attempt.wait(limit: TranscriptCorrection.waitAfterCut, onStatus: onStatus)
                } else {
                    await attempt.cancel()
                    result = await attempt.wait(limit: .zero, onStatus: onStatus)
                }
                await attempt.awaitLocalCleanup()
                try Task.checkCancellation()
                guard try await correctionRouteStillMatches(
                    episode: episode, cues: cues, metadata: metadata
                ) else {
                    payload.transcriptCorrected = true
                    Self.reportTranscriptCorrectionSkipped(
                        onStatus: onStatus, reason: "The correction destination changed while waiting",
                        metadata: result.metadata ?? metadata, requestStarts: result.requestStarts,
                        replies: Self.usableReplies(in: result), outcome: result)
                    return
                }
                payload.transcriptCorrected = true
                if previous != metadata {
                    Self.reportTranscriptCorrectionSkipped(
                        onStatus: onStatus, reason: "The correction destination changed during the attempt",
                        metadata: result.metadata ?? metadata, requestStarts: result.requestStarts,
                        replies: Self.usableReplies(in: result), outcome: result)
                    return
                }
                Self.applyTranscriptCorrections(result, cues: cues, to: &payload, onStatus: onStatus) { content in
                    TranscriptCorrectionReviewLog(libraryURL: store.url)
                        .append(content, episode: episode)
                }
                return
            }
            guard case .local(let currentMetadata) = correctionSelection(
                episode: episode, cues: cues, buildSender: false
            ), currentMetadata == metadata else {
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: "The correction destination changed before work started",
                    metadata: metadata, requestStarts: 0, replies: 0)
                return
            }
            _ = await attempt.startLocal(cueTexts: cueTexts, metadata: metadata) { [runner] in
                await self.runLocalCorrectionPass(episode: episode, cues: cues, runner: runner, onStatus: onStatus)
            }
            let result = await attempt.wait(limit: TranscriptCorrection.waitAfterCut, onStatus: onStatus)
            await attempt.awaitLocalCleanup()
            try Task.checkCancellation()
            guard try await correctionRouteStillMatches(
                episode: episode, cues: cues, metadata: metadata
            ) else {
                payload.transcriptCorrected = true
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: "The correction destination changed while waiting",
                    metadata: result.metadata ?? metadata, requestStarts: result.requestStarts,
                    replies: Self.usableReplies(in: result), outcome: result)
                return
            }
            payload.transcriptCorrected = true
            Self.applyTranscriptCorrections(result, cues: cues, to: &payload, onStatus: onStatus) { content in
                TranscriptCorrectionReviewLog(libraryURL: store.url)
                    .append(content, episode: episode)
            }
        case .cloud(let plan):
            try await requireCorrectionAdmission(for: episode.itemID)
            if hadAttempt {
                let previous = await attempt.currentMetadata()
                let result: TranscriptCorrectionAttempt.Outcome
                if previous == plan.metadata {
                    result = await attempt.wait(limit: cloudWait, onStatus: onStatus)
                } else {
                    await attempt.cancel()
                    result = await attempt.wait(limit: .zero, onStatus: onStatus)
                }
                try Task.checkCancellation()
                if previous != plan.metadata {
                    payload.transcriptCorrected = true
                    Self.reportTranscriptCorrectionSkipped(
                        onStatus: onStatus, reason: "The correction destination changed during the attempt",
                        metadata: result.metadata ?? plan.metadata, requestStarts: result.requestStarts,
                        replies: Self.usableReplies(in: result), outcome: result)
                    return
                }
                guard try await correctionRouteStillMatches(
                    episode: episode, cues: cues, metadata: plan.metadata
                ) else {
                    payload.transcriptCorrected = true
                    Self.reportTranscriptCorrectionSkipped(
                        onStatus: onStatus, reason: "The correction destination changed while waiting",
                        metadata: result.metadata ?? plan.metadata, requestStarts: result.requestStarts,
                        replies: Self.usableReplies(in: result), outcome: result)
                    return
                }
                payload.transcriptCorrected = true
                Self.applyTranscriptCorrections(result, cues: cues, to: &payload, onStatus: onStatus) { content in
                    TranscriptCorrectionReviewLog(libraryURL: store.url)
                        .append(content, episode: episode)
                }
                return
            }
            guard case .cloud(let current) = correctionSelection(
                episode: episode, cues: cues, buildSender: false
            ),
                  current.metadata == plan.metadata else {
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: "The correction destination changed before work started",
                    metadata: plan.metadata, requestStarts: 0, replies: 0)
                return
            }
            _ = await attempt.startObservedCloud(
                cueTexts: cueTexts, metadata: plan.metadata,
                first: correctionRequest(plan: plan, episode: episode, episodeID: episode.itemID, cues: cues, onStatus: onStatus),
                second: correctionRequest(plan: plan, episode: episode, episodeID: episode.itemID, cues: cues, onStatus: onStatus))
            let result = await attempt.wait(limit: cloudWait, onStatus: onStatus)
            try Task.checkCancellation()
            guard try await correctionRouteStillMatches(
                episode: episode, cues: cues, metadata: plan.metadata
            ) else {
                payload.transcriptCorrected = true
                Self.reportTranscriptCorrectionSkipped(
                    onStatus: onStatus, reason: "The correction destination changed while waiting",
                    metadata: result.metadata ?? plan.metadata, requestStarts: result.requestStarts,
                    replies: Self.usableReplies(in: result), outcome: result)
                return
            }
            payload.transcriptCorrected = true
            Self.applyTranscriptCorrections(result, cues: cues, to: &payload, onStatus: onStatus) { content in
                TranscriptCorrectionReviewLog(libraryURL: store.url)
                    .append(content, episode: episode)
            }
        }
    }

    private var effectiveTranscriptCorrectionPreferences: TranscriptCorrectionPreferences? {
        transcriptCorrectionPreferences ?? labelling.map {
            TranscriptCorrectionPreferences(preferences: $0.preferences.preferences)
        }
    }

    /// Shared destination and model eligibility check. Cloud prepare sets
    /// `requireProviderKey: false` because Google runs the requests itself.
    func correctionDestinationSelection(requireProviderKey: Bool) -> CorrectionDestinationSelection {
        guard let preferences = effectiveTranscriptCorrectionPreferences else { return .disabled }
        if preferences.hasUnsupportedSavedDestination {
            return .skipped(.init(destination: "unavailable", provider: nil, modelID: nil, level: nil),
                            "The saved correction destination is unsupported")
        }
        guard preferences.isEnabled else { return .disabled }

        switch preferences.destination {
        case .unavailable:
            return .skipped(.init(destination: "unavailable", provider: nil, modelID: nil, level: nil),
                            "The correction destination is unavailable")
        case .local:
            return .local(.init(destination: "local", provider: nil, modelID: nil, level: nil))
        case .provider(let provider):
            let baseMetadata = TranscriptCorrectionAttempt.Metadata(
                destination: "provider", provider: provider.rawValue, modelID: nil, level: nil)
            let adLabellerPreferences: AdLabellerPreferences
            if let services = labelling {
                adLabellerPreferences = services.preferences
            } else if !requireProviderKey {
                adLabellerPreferences = AdLabellerPreferences(preferences: preferences.preferences)
            } else {
                return .skipped(baseMetadata, "Correction services are unavailable")
            }
            let correctionModelKey = TranscriptCorrectionPreferences.providerModelKeyPrefix + provider.rawValue
            if preferences.preferences.object(forKey: correctionModelKey) != nil {
                guard let saved = preferences.modelID(for: provider),
                      TranscriptCorrectionPreferences.isValid(model: saved, for: provider) else {
                    return .skipped(baseMetadata, "The saved correction model is unavailable")
                }
            }
            guard let setting = preferences.resolved(adLabeller: adLabellerPreferences),
                  setting.provider == provider else {
                return .skipped(baseMetadata, "The selected correction model is unavailable")
            }
            let metadata = TranscriptCorrectionAttempt.Metadata(
                destination: "provider", provider: provider.rawValue,
                modelID: setting.modelID, level: setting.level)
            if requireProviderKey, let services = labelling {
                let keyStore = (services.keyStore as? ActiveProviderKeyStore)?.slot(for: provider) ?? services.keyStore
                if provider.requiresSavedKey, !keyStore.hasKey() {
                    return .skipped(metadata, "The saved key for the selected correction provider is unavailable")
                }
            }
            return .provider(setting, metadata)
        }
    }

    func runLocalCorrectionPass(
        episode: PodcastEpisode,
        cues: [LabellerCue],
        runner: any PodcastPipelineRunning,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async -> (first: [TranscriptCorrection.Replacement]?, second: [TranscriptCorrection.Replacement]?, failureReason: String?) {
        do {
            let (first, second) = try await LocalTranscriptCorrection.run(
                episodeTitle: episode.title, showNotes: episode.notes, cues: cues,
                configuration: transcriptCorrectionLocalConfiguration ?? .resolved(),
                runner: runner, onStatus: onStatus)
            return (first, second, nil)
        } catch is CancellationError {
            return (nil, nil, "Local correction was cancelled")
        } catch {
            return (nil, nil, Self.safeLocalCorrectionFailure(error))
        }
    }

    private func correctionSelection(
        episode: PodcastEpisode, cues: [LabellerCue], buildSender: Bool = true
    ) -> TranscriptCorrectionSelection {
        switch correctionDestinationSelection(requireProviderKey: true) {
        case .disabled:
            return .disabled
        case .skipped(let metadata, let reason):
            return .skipped(metadata, reason)
        case .local(let metadata):
            return .local(metadata)
        case .provider(let setting, let metadata):
            guard let services = labelling else {
                return .skipped(metadata, "Correction services are unavailable")
            }
            let provider = setting.provider
            let keyStore = (services.keyStore as? ActiveProviderKeyStore)?.slot(for: provider) ?? services.keyStore
            let shouldBuildSender = buildSender && Self.correctionInputFits(cues)
            var sender: (any LabellerSending)?
            if shouldBuildSender {
                do {
                    if let transcriptCorrectionSenderFactory {
                        sender = try transcriptCorrectionSenderFactory(provider)
                    } else if let injectedFactory = services.transcriptCorrectionSenderFactory {
                        sender = try injectedFactory(provider)
                    } else if services.keyStore is ActiveProviderKeyStore {
                        sender = try LabellerSenderFactory.make(provider: provider, keyStore: keyStore)
                    } else {
                        return .skipped(metadata, "No provider-bound correction sender is configured")
                    }
                } catch let failure as LabellerFailure {
                    return .skipped(metadata, Self.safeCorrectionFailure(failure))
                } catch {
                    return .skipped(metadata, "The selected correction provider is unavailable")
                }
            }
            let prompt = shouldBuildSender
                ? TranscriptCorrection.prompt(episodeTitle: episode.title, showNotes: episode.notes, cues: cues)
                : ""
            return .cloud(TranscriptCorrectionPlan(
                prompt: prompt, setting: setting, metadata: metadata,
                sender: shouldBuildSender ? sender : nil))
        }
    }

    private func requireCorrectionAdmission(for episodeID: ItemID) async throws {
        try Task.checkCancellation()
        _ = try await store.checkBackgroundPreparation(for: episodeID)
        try await store.requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        try Task.checkCancellation()
    }

    private func correctionRouteStillMatches(
        episode: PodcastEpisode, cues: [LabellerCue], metadata: TranscriptCorrectionAttempt.Metadata
    ) async throws -> Bool {
        try await requireCorrectionAdmission(for: episode.itemID)
        switch correctionSelection(episode: episode, cues: cues, buildSender: false) {
        case .local(let current): return current == metadata
        case .cloud(let current): return current.metadata == metadata
        case .disabled, .skipped: return false
        }
    }

    private func correctionRequest(
        plan: TranscriptCorrectionPlan,
        episode: PodcastEpisode,
        episodeID: ItemID,
        cues: [LabellerCue],
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) -> TranscriptCorrectionAttempt.ObservedCloudRequest {
        guard let sender = plan.sender else {
            return { _ in
                .init(replacements: nil, failureReason: "No provider-bound correction sender is configured")
            }
        }
        return { context in
            do {
                try Task.checkCancellation()
                try await self.requireCorrectionAdmission(for: episodeID)
                guard case .cloud(let current) = await self.correctionSelection(
                    episode: episode, cues: cues, buildSender: false
                ), current.metadata == plan.metadata else {
                    return .init(replacements: nil, failureReason: "The correction destination changed before sending")
                }
                try Task.checkCancellation()
                var request = LabellerRequest(prompt: plan.prompt, modelID: plan.setting.modelID,
                                              reasoningLevel: plan.setting.level)
                request.observer = context.observer
                let response = try await sender.send(
                    request,
                    onRequestStarted: {
                        let starts = context.markStarted()
                        guard starts > 0 else { return }
                        onStatus(PodcastPreparationProgress(
                            stage: "transcript.correct.request", detail: "A correction request started",
                            evidence: Self.correctionEvidence(
                                applied: 0, held: 0, refused: 0, replies: 0, requestStarts: starts,
                                metadata: plan.metadata)))
                    },
                    onProgress: { progress in context.onProgressBytes(progress.bytesReceived) })
                guard let parsed = TranscriptCorrection.parse(reply: response.text) else {
                    return .init(replacements: nil,
                                 failureReason: "The provider returned an unusable correction reply",
                                 requestOutcome: .invalid)
                }
                return .init(replacements: parsed, failureReason: nil, requestOutcome: .usable)
            } catch {
                return .init(replacements: nil, failureReason: Self.safeCorrectionFailure(error),
                             requestOutcome: Self.correctionFailureOutcome(error))
            }
        }
    }

    private static func correctionFailureOutcome(_ error: any Error) -> TranscriptCorrectionRequestOutcome? {
        if error is CancellationError { return .cancelled }
        guard let failure = error as? LabellerFailure else { return nil }
        return TranscriptCorrectionRequestOutcome(failure)
    }

    static func correctionInputFits(_ cues: [LabellerCue]) -> Bool {
        guard !cues.isEmpty, cues.count <= Transcript.maximumCueCount else { return false }
        var bytes = 0
        for cue in cues {
            let count = cue.text.utf8.count
            guard count <= TranscriptCue.maximumTextUTF8Bytes,
                  bytes <= Transcript.maximumTextUTF8Bytes - count else { return false }
            bytes += count
        }
        return true
    }

    private static func usableReplies(in result: TranscriptCorrectionAttempt.Outcome) -> Int {
        (result.first == nil ? 0 : 1) + (result.second == nil ? 0 : 1)
    }

    static func applyTranscriptCorrections(
        _ result: TranscriptCorrectionAttempt.Outcome,
        cues: [LabellerCue],
        to payload: inout WorkerPayload,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void,
        record: (TranscriptCorrectionReview.Content) -> Void
    ) {
        payload.transcriptCorrected = true
        guard result.end == .replies else {
            let reason: String
            switch result.end {
            case .deadline: reason = "Correction did not finish before the four-minute wait ended"
            case .cancelled: reason = "Correction was cancelled"
            case .staleInput: reason = "The transcript changed during retry; earlier correction replies were discarded"
            case .settingsChanged: reason = "The correction destination changed during the attempt"
            case .replies: reason = "Correction did not finish"
            }
            reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: reason, metadata: result.metadata,
                requestStarts: result.requestStarts, replies: usableReplies(in: result),
                outcome: result)
            return
        }
        guard let first = result.first, let second = result.second else {
            let usable = usableReplies(in: result)
            let providerReason = result.failureReasons.first.map { ": \($0)" } ?? ""
            reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: "Only \(usable) of 2 correction replies were usable\(providerReason)",
                metadata: result.metadata, requestStarts: result.requestStarts, replies: usable,
                outcome: result)
            return
        }
        guard !payload.cues.isEmpty, payload.text != nil else {
            reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: "The worker retained no transcript text to correct",
                metadata: result.metadata, requestStarts: result.requestStarts, replies: 2,
                outcome: result)
            return
        }
        let retainedText = payload.cues.map(\.text).joined(separator: "\n")
        let (candidates, held) = TranscriptCorrection.agreeingCandidates(first, second)
        var accepted: [TranscriptCorrection.Replacement] = []
        var refused = 0
        for candidate in candidates {
            if TranscriptCorrection.guardReplacement(candidate.from, candidate.to, text: retainedText) == nil {
                accepted.append(candidate)
            } else {
                refused += 1
            }
        }
        let applied = TranscriptCorrection.apply(accepted, cues: &payload.cues, text: &payload.text)
        record(TranscriptCorrectionReview.content(
            metadata: result.metadata, first: first, second: second, text: retainedText,
            applied: applied, held: held, refused: refused))
        onStatus(PodcastPreparationProgress(
            stage: "transcript.correct.complete",
            detail: "\(applied) fixes applied, \(held) held",
            evidence: correctionResultEvidence(
                applied: applied, held: held, refused: refused, replies: 2,
                requestStarts: result.requestStarts,
                metadata: result.metadata ?? .init(destination: "unavailable", provider: nil, modelID: nil, level: nil),
                outcome: result)))
    }

    /// Reports one skipped correction with the attempt's frozen evidence when a
    /// run is interrupted before any complete or skipped summary was emitted.
    func reportInterruptedTranscriptCorrectionIfNeeded(
        attempt: TranscriptCorrectionAttempt,
        alreadyReported: Bool,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async {
        guard !alreadyReported, let outcome = await attempt.finishedOutcome(),
              outcome.requestStarts > 0 else { return }
        Self.reportTranscriptCorrectionSkipped(
            onStatus: onStatus,
            reason: "Correction was interrupted before results could be applied",
            metadata: outcome.metadata,
            requestStarts: outcome.requestStarts,
            replies: Self.usableReplies(in: outcome),
            outcome: outcome)
    }

    static func reportTranscriptCorrectionSkipped(
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void,
        reason: String,
        metadata: TranscriptCorrectionAttempt.Metadata?,
        requestStarts: Int,
        replies: Int,
        outcome: TranscriptCorrectionAttempt.Outcome? = nil
    ) {
        let safeReason = String(reason.prefix(200))
        onStatus(PodcastPreparationProgress(
            stage: "transcript.correct.skipped",
            detail: safeReason,
            evidence: correctionResultEvidence(
                applied: 0, held: 0, refused: 0, replies: replies,
                requestStarts: requestStarts,
                metadata: metadata ?? .init(destination: "unavailable", provider: nil, modelID: nil, level: nil),
                outcome: outcome)))
    }

    private static func correctionResultEvidence(
        applied: Int, held: Int, refused: Int, replies: Int, requestStarts: Int,
        metadata: TranscriptCorrectionAttempt.Metadata,
        outcome: TranscriptCorrectionAttempt.Outcome?
    ) -> PreparationEvidence? {
        var fields = correctionFields(
            applied: applied, held: held, refused: refused, replies: replies,
            requestStarts: requestStarts, metadata: metadata)
        let baseline = try? PreparationEvidence(kind: "transcript-correction", fields: fields)
        if let diagnostics = outcome?.diagnostics {
            for (key, value) in diagnostics.requestFields { fields[key] = value }
        }
        fields["endReason"] = endReason(outcome?.end)
        return (try? PreparationEvidence(kind: "transcript-correction", fields: fields)) ?? baseline
    }

    private static func endReason(_ end: TranscriptCorrectionAttempt.Outcome.End?) -> String {
        guard let end else { return "not-started" }
        return switch end {
        case .replies: "replies"
        case .deadline: "deadline"
        case .cancelled: "cancelled"
        case .staleInput: "stale-input"
        case .settingsChanged: "settings-changed"
        }
    }

    private static func correctionFields(
        applied: Int, held: Int, refused: Int, replies: Int, requestStarts: Int,
        metadata: TranscriptCorrectionAttempt.Metadata
    ) -> [String: String] {
        var fields = [
            "applied": String(applied),
            "held": String(held),
            "refused": String(refused),
            "replies": String(replies),
            "requestStarts": String(requestStarts),
            "correctionRevision": "transcript-correction-v1",
            "destination": metadata.destination,
        ]
        if let provider = metadata.provider { fields["provider"] = provider }
        if let modelID = metadata.modelID { fields["modelID"] = modelID }
        if let level = metadata.level { fields["level"] = level }
        return fields
    }

    private static func correctionEvidence(
        applied: Int, held: Int, refused: Int, replies: Int, requestStarts: Int,
        metadata: TranscriptCorrectionAttempt.Metadata
    ) -> PreparationEvidence? {
        try? PreparationEvidence(
            kind: "transcript-correction",
            fields: correctionFields(applied: applied, held: held, refused: refused,
                                     replies: replies, requestStarts: requestStarts, metadata: metadata))
    }

    private static func safeCorrectionFailure(_ error: any Error) -> String {
        guard let failure = error as? LabellerFailure else {
            if error is CancellationError { return "The correction request was cancelled" }
            return "The correction provider request failed"
        }
        return switch failure {
        case .rateLimited: "The correction provider is temporarily rate limited"
        case .temporary: "A temporary correction provider problem occurred"
        case .keyRejected: "The correction provider rejected its saved key"
        case .modelUnavailable: "The selected correction model is unavailable"
        case .usageLimit: "The correction provider usage limit was reached"
        case .unusableAnswer: "The correction provider returned an unusable reply"
        case .commandLineToolUnavailable: "The selected correction tool is unavailable"
        case .toolsNotDisableable: "The selected correction tool can't be limited to text only"
        }
    }

    private static func safeLocalCorrectionFailure(_ error: any Error) -> String {
        if let failure = error as? LocalTranscriptCorrectionError {
            switch failure {
            case .inputTooLarge: return "The retained transcript is too large for local correction"
            case .modelUnavailable: return "The local correction model is unavailable"
            case .modelChanged: return "The local correction model changed during the run"
            case .emptyTranscript: return "The retained transcript has no text to correct"
            case .malformedResponse, .identityMismatch, .incompleteResponse:
                return "The local correction worker returned an unusable result"
            case .workerFailed: return "The local correction worker could not finish"
            }
        }
        if error is CancellationError { return "Local correction was cancelled" }
        return "The local correction worker failed"
    }
}
