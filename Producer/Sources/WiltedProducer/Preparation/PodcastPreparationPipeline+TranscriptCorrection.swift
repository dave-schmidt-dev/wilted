import Foundation
import WiltedDomain

extension PodcastPreparationPipeline {
    /// One correction request's prompt, built before the label request so the
    /// two correction calls can overlap the label request and the cut call.
    struct TranscriptCorrectionPlan: Sendable {
        let prompt: String
    }

    /// The correction pass's request for one episode, or nil when the provider
    /// is not an OpenCode one: nothing is sent and nothing is reported.
    static func transcriptCorrectionPlan(
        episode: PodcastEpisode, cues: [LabellerCue], provider: AdLabellerProvider
    ) -> TranscriptCorrectionPlan? {
        guard provider == .opencodeGoKey || provider == .openCodeCLI else { return nil }
        return TranscriptCorrectionPlan(prompt: TranscriptCorrection.prompt(
            episodeTitle: episode.title, showNotes: episode.notes, cues: cues))
    }

    /// One correction request. Never throws: a request that fails, times out or
    /// is cancelled yields nil, and the episode is published uncorrected. The
    /// request is not counted against the daily cap.
    static func sendTranscriptCorrection(
        _ plan: TranscriptCorrectionPlan?, sender: any LabellerSending
    ) async -> [TranscriptCorrection.Replacement]? {
        guard let plan else { return nil }
        do {
            let response = try await sender.send(
                LabellerRequest(
                    prompt: plan.prompt,
                    modelID: TranscriptCorrection.modelID,
                    reasoningLevel: TranscriptCorrection.level),
                onRequestStarted: {},
                onProgress: { _ in })
            return TranscriptCorrection.parse(reply: response.text)
        } catch {
            return nil
        }
    }

    /// Waits for both correction replies after the cut has finished, for at most
    /// `limit`. The wait is reported first so it is never silent. When the limit
    /// passes, or the run is cancelled, both requests are cancelled and yield nil.
    static func awaitTranscriptCorrections(
        plan: TranscriptCorrectionPlan?,
        first: Task<[TranscriptCorrection.Replacement]?, Never>,
        second: Task<[TranscriptCorrection.Replacement]?, Never>,
        limit: Duration = TranscriptCorrection.waitAfterCut,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async -> ([TranscriptCorrection.Replacement]?, [TranscriptCorrection.Replacement]?) {
        guard plan != nil else { return (nil, nil) }
        onStatus(PodcastPreparationProgress(
            stage: "transcript.correct.wait",
            detail: "waiting up to \(limit.components.seconds) s for name and spelling fixes"))
        let timer = Task {
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            first.cancel()
            second.cancel()
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            (await first.value, await second.value)
        } onCancel: {
            first.cancel()
            second.cancel()
        }
    }

    /// Applies the corrections both replies agreed on and the guard accepted.
    /// Never throws and never fails the run: without two usable replies, or
    /// with no stored cues to correct, the episode is published uncorrected
    /// and the skip is reported.
    static func applyTranscriptCorrections(
        plan: TranscriptCorrectionPlan?,
        first: [TranscriptCorrection.Replacement]?,
        second: [TranscriptCorrection.Replacement]?,
        cues: [LabellerCue],
        to payload: inout WorkerPayload,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) {
        guard plan != nil else { return }
        guard let first, let second else {
            reportCorrectionSkipped(
                onStatus: onStatus, reason: "only one correction reply was usable",
                replies: (first == nil ? 0 : 1) + (second == nil ? 0 : 1))
            return
        }
        guard !payload.cues.isEmpty else {
            reportCorrectionSkipped(onStatus: onStatus, reason: "the cut kept no transcript cues", replies: 2)
            return
        }
        let transcriptText = cues.map { $0.text }.joined(separator: "\n")
        let (candidates, held) = TranscriptCorrection.agreeingCandidates(first, second)
        var accepted: [TranscriptCorrection.Replacement] = []
        var refused = 0
        for candidate in candidates {
            if TranscriptCorrection.guardReplacement(candidate.from, candidate.to, text: transcriptText) == nil {
                accepted.append(candidate)
            } else {
                refused += 1
            }
        }
        let applied = TranscriptCorrection.apply(accepted, cues: &payload.cues, text: &payload.text)
        onStatus(PodcastPreparationProgress(
            stage: "transcript.correct.complete",
            detail: "\(applied) fixes applied, \(held) held",
            evidence: correctionEvidence(applied: applied, held: held, refused: refused, replies: 2)))
    }

    private static func reportCorrectionSkipped(
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void,
        reason: String,
        replies: Int
    ) {
        onStatus(PodcastPreparationProgress(
            stage: "transcript.correct.skipped",
            detail: reason,
            evidence: correctionEvidence(applied: 0, held: 0, refused: 0, replies: replies)))
    }

    private static func correctionEvidence(applied: Int, held: Int, refused: Int, replies: Int)
        -> PreparationEvidence? {
        try? PreparationEvidence(kind: "transcript-correction", fields: [
            "applied": String(applied),
            "held": String(held),
            "refused": String(refused),
            "replies": String(replies),
            "modelID": TranscriptCorrection.modelID,
            "level": TranscriptCorrection.level,
        ])
    }
}
