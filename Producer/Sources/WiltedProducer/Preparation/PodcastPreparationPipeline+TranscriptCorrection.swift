import Foundation
import WiltedDomain

extension PodcastPreparationPipeline {
    /// One correction request's prompt, built before the label request so the
    /// two correction calls can overlap the label request and the cut call.
    struct TranscriptCorrectionPlan: Sendable {
        let prompt: String
        /// The provider, model and level the two requests run with.
        let setting: TranscriptCorrectionPreferences.Resolved
    }

    /// What a correction runs with, or nil when none runs: switched off, or the
    /// chosen provider needs a key that is not saved. Independent of the ad-finding
    /// switch. A missing command-line tool needs no check here: its sender
    /// refuses the request and the correction is skipped like any other failure.
    static func transcriptCorrectionSetting(_ services: PodcastLabellingServices) -> TranscriptCorrectionPreferences.Resolved? {
        guard let setting = TranscriptCorrectionPreferences(preferences: services.preferences.preferences)
            .resolved(adLabeller: services.preferences),
            !setting.provider.requiresSavedKey || services.keyStore.hasKey() else { return nil }
        return setting
    }

    /// The correction pass's request for one episode, or nil when none runs.
    static func transcriptCorrectionPlan(
        episode: PodcastEpisode, cues: [LabellerCue], services: PodcastLabellingServices
    ) -> TranscriptCorrectionPlan? {
        guard let setting = transcriptCorrectionSetting(services) else { return nil }
        return TranscriptCorrectionPlan(
            prompt: TranscriptCorrection.prompt(episodeTitle: episode.title, showNotes: episode.notes, cues: cues),
            setting: setting)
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
                    modelID: plan.setting.modelID,
                    reasoningLevel: plan.setting.level),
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

    /// The correction for every route that did not already run it in the labelled
    /// attempt: the transcript only exists once the worker returns, so both requests
    /// start now and are awaited (at most `waitAfterCut`) before commit. Needs only a
    /// labelling sender and the correction setting, not the ad-finding switch.
    /// Never throws and never fails the run; cancelling the run cancels the requests.
    func correctTranscriptBeforeCommit(
        _ payload: inout WorkerPayload, episode: PodcastEpisode,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async {
        guard !payload.transcriptCorrected, !payload.cues.isEmpty, let services = labelling else { return }
        let cues = payload.cues.enumerated().map {
            LabellerCue(id: $0.offset, start: $0.element.startSeconds, end: $0.element.endSeconds,
                        text: $0.element.text)
        }
        let plan = Self.transcriptCorrectionPlan(episode: episode, cues: cues, services: services)
        guard plan != nil else { return }
        let sender = services.sender
        let first = Task { await Self.sendTranscriptCorrection(plan, sender: sender) }
        let second = Task { await Self.sendTranscriptCorrection(plan, sender: sender) }
        defer { first.cancel(); second.cancel() }
        let (one, two) = await Self.awaitTranscriptCorrections(
            plan: plan, first: first, second: second, onStatus: onStatus)
        Self.applyTranscriptCorrections(
            plan: plan, first: one, second: two, cues: cues, to: &payload, onStatus: onStatus)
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
        guard let setting = plan?.setting else { return }
        payload.transcriptCorrected = true
        guard let first, let second else {
            reportCorrectionSkipped(
                onStatus: onStatus, reason: "only one correction reply was usable", setting: setting,
                replies: (first == nil ? 0 : 1) + (second == nil ? 0 : 1))
            return
        }
        guard !payload.cues.isEmpty else {
            reportCorrectionSkipped(
                onStatus: onStatus, reason: "the cut kept no transcript cues", setting: setting, replies: 2)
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
            evidence: correctionEvidence(applied: applied, held: held, refused: refused, replies: 2,
                                     setting: setting)))
    }

    private static func reportCorrectionSkipped(
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void,
        reason: String,
        setting: TranscriptCorrectionPreferences.Resolved,
        replies: Int
    ) {
        onStatus(PodcastPreparationProgress(
            stage: "transcript.correct.skipped",
            detail: reason,
            evidence: correctionEvidence(applied: 0, held: 0, refused: 0, replies: replies, setting: setting)))
    }

    private static func correctionEvidence(
        applied: Int, held: Int, refused: Int, replies: Int, setting: TranscriptCorrectionPreferences.Resolved
    ) -> PreparationEvidence? {
        try? PreparationEvidence(kind: "transcript-correction", fields: [
            "applied": String(applied),
            "held": String(held),
            "refused": String(refused),
            "replies": String(replies),
            "provider": setting.provider.rawValue,
            "modelID": setting.modelID,
            "level": setting.level,
        ])
    }
}
