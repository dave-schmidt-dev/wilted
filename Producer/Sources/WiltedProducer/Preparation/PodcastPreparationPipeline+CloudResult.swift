import Foundation
import WiltedDomain

/// Turns a collected job answer into the same worker payload a preparation on
/// this Mac would commit.
extension PodcastPreparationPipeline {
    // MARK: - Cloud result assembly

    func buildCloudPayload(
        collected: CollectedCloudAnswer, mark: PodcastCloudRequestMark,
        policy: PodcastPreparationPolicySnapshot,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) throws -> WorkerPayload {
        switch mark.adFinding {
        case .requested:
            if collected.adsOutcome == "checked" {
                var payload = try Self.decode(
                    collected.workerData, evenOutVoiceLoudness: policy.evenOutVoiceLoudness)
                guard payload.adRemovalOutcome != "disabled",
                      payload.audioChanged == collected.outputChanged else {
                    throw PodcastCloudSaveError.malformed
                }
                onStatus(PodcastPreparationProgress(
                    stage: "ads.label.complete",
                    detail: "\(collected.adsBreakCount) breaks, \(collected.adsRejected.count) rejected",
                    evidence: try? PreparationEvidence(kind: "labeller-result", fields: [
                        "breaks": String(collected.adsBreakCount),
                        "rejected": String(collected.adsRejected.count),
                        "provider": Self.cloudLabelledRunProvenance.provider,
                        "modelID": Self.cloudLabelledRunProvenance.modelID,
                        "level": Self.cloudLabelledRunProvenance.level,
                    ])))
                reportLeftInBreaks(
                    workerLeftIn: payload.labelledLeftIn, rejected: collected.adsRejected,
                    cues: collected.cues, onStatus: onStatus)
                payload.adsMayRemain = payload.adsMayRemain || !collected.adsRejected.isEmpty
                return payload
            }
            guard collected.adsOutcome == "failed" else { throw PodcastCloudSaveError.malformed }
            var payload = try Self.decode(collected.workerData, evenOutVoiceLoudness: false)
            guard !payload.audioChanged, !collected.outputChanged else { throw PodcastCloudSaveError.malformed }
            let stop = Self.cloudAdsStop(collected.adsFailure ?? "temporary")
            onStatus(PodcastPreparationProgress(
                stage: "ads.label.stop", detail: stop.sentence,
                evidence: try? PreparationEvidence(kind: "labeller-stop", fields: ["kind": stop.kind])))
            let warning = "Some ads may remain: \(stop.sentence)"
            try Self.applyWholeOriginalFallback(
                to: &payload, outcome: "uncertain", warning: warning, keepingOriginal: true)
            onStatus(PodcastPreparationProgress(stage: "ads.uncertain", detail: warning))
            return payload

        case .adRemovalOff:
            guard collected.adsOutcome == "off" else { throw PodcastCloudSaveError.malformed }
            let payload = try Self.decode(collected.workerData, evenOutVoiceLoudness: false)
            guard payload.adRemovalOutcome == "disabled",
                  payload.audioChanged == collected.outputChanged else {
                throw PodcastCloudSaveError.malformed
            }
            return payload

        case .switchOff, .notConfirmed, .cloudNotConfirmed:
            guard collected.adsOutcome == "off" else { throw PodcastCloudSaveError.malformed }
            let notSent: RemoteLabellingNotSent = switch mark.adFinding {
            case .switchOff: .switchOff
            case .notConfirmed: .notConfirmed
            case .cloudNotConfirmed: .cloudNotConfirmed
            default: .switchOff
            }
            onStatus(PodcastPreparationProgress(
                stage: "ads.not-sent", detail: notSent.sentence,
                evidence: try? PreparationEvidence(kind: notSent.kind, fields: [:])))
            var payload = try Self.decode(collected.workerData, evenOutVoiceLoudness: false)
            guard !payload.audioChanged, !collected.outputChanged else { throw PodcastCloudSaveError.malformed }
            try Self.applyWholeOriginalFallback(
                to: &payload, outcome: "disabled", warning: notSent.warning, keepingOriginal: true)
            return payload
        }
    }

    func applyCloudSpelling(
        _ payload: inout WorkerPayload, mark: PodcastCloudRequestMark,
        spelling: CollectedCloudSpelling?, episode: PodcastEpisode,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws {
        if mark.spelling == .off { return }
        if mark.spelling == .skipped {
            Self.reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: "Transcript correction was skipped for this cloud request",
                metadata: .init(destination: "unavailable", provider: nil, modelID: nil, level: nil),
                requestStarts: 0, replies: 0)
            return
        }
        let metadata: TranscriptCorrectionAttempt.Metadata = mark.spelling == .requested
            ? .init(destination: "provider", provider: "google-cloud", modelID: "gemini-helium", level: "low")
            : .init(destination: "local", provider: nil, modelID: nil, level: nil)
        let requestStarts = mark.spelling == .requested && spelling?.requested == true ? 2 : 0
        let retainedCues = payload.cues.enumerated().map {
            LabellerCue(id: $0.offset, start: $0.element.startSeconds, end: $0.element.endSeconds, text: $0.element.text)
        }
        guard !retainedCues.isEmpty else {
            Self.reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: "The final transcript has no retained cues",
                metadata: metadata, requestStarts: requestStarts, replies: 0)
            return
        }
        guard Self.correctionInputFits(retainedCues) else {
            Self.reportTranscriptCorrectionSkipped(
                onStatus: onStatus, reason: "The retained transcript is too large for correction",
                metadata: metadata, requestStarts: requestStarts, replies: 0)
            return
        }
        let outcome: TranscriptCorrectionAttempt.Outcome
        if mark.spelling == .requested {
            var parsed: [[TranscriptCorrection.Replacement]?] = [nil, nil]
            var reasons: [String] = []
            if let spelling, spelling.requested {
                for index in 0..<2 {
                    if index < spelling.replies.count, let raw = spelling.replies[index] {
                        if let list = TranscriptCorrection.parse(reply: raw) { parsed[index] = list }
                        else { reasons.append("The provider returned an unusable correction reply") }
                    } else if index < spelling.failures.count, let code = spelling.failures[index] {
                        reasons.append(Self.cloudSpellingFailureSentence(code))
                    } else {
                        reasons.append("The correction reply was missing")
                    }
                }
            } else {
                reasons = ["The cloud result did not include spelling replies"]
            }
            outcome = TranscriptCorrectionAttempt.Outcome(
                end: .replies, metadata: metadata, first: parsed[0], second: parsed[1],
                requestStarts: requestStarts, failureReasons: reasons)
        } else {
            let attempt = TranscriptCorrectionAttempt()
            _ = await attempt.startLocal(cueTexts: retainedCues.map(\.text), metadata: metadata) { [runner] in
                await self.runLocalCorrectionPass(
                    episode: episode, cues: retainedCues, runner: runner, onStatus: onStatus)
            }
            outcome = await attempt.wait(limit: TranscriptCorrection.waitAfterCut, onStatus: onStatus)
            await attempt.awaitLocalCleanup()
            try Task.checkCancellation()
        }
        Self.applyTranscriptCorrections(outcome, cues: retainedCues, to: &payload, onStatus: onStatus) { content in
            TranscriptCorrectionReviewLog(libraryURL: store.url).append(content, episode: episode)
        }
    }

    func storedCloudPreparationResult(
        episodeID: ItemID, ticket: WorkTicket, stored: StoredAudioRevision, transcript: Transcript
    ) async throws -> PodcastPreparationResult {
        let entries = (try? await store.preparationJournal(for: Self.requestID(for: episodeID))) ?? []
        let matching = entries.filter {
            $0.status.attempt?.requestSequence == ticket.requestSequence
                && $0.status.attempt?.attemptCount == max(1, ticket.attemptCount)
        }
        let fields = matching.last(where: { $0.status.evidence?.kind == "worker-result" })?.status.evidence?.fields
        let adSegments: [PodcastAdSegment] = matching.compactMap { entry in
            guard let ev = entry.status.evidence, ev.kind == "advertisement",
                  let start = ev.fields["startSeconds"].flatMap(Double.init),
                  let end = ev.fields["endSeconds"].flatMap(Double.init),
                  let label = ev.fields["label"],
                  let conf = ev.fields["confidence"].flatMap(Double.init) else { return nil }
            return PodcastAdSegment(
                startSeconds: start, endSeconds: end, label: label, confidence: conf,
                kind: ev.fields["removalKind"] ?? PodcastAdSegment.defaultKind)
        }
        return PodcastPreparationResult(
            revision: stored.revision, mediaURL: stored.mediaURL, transcript: transcript,
            adSegments: adSegments, removedSeconds: fields?["removedSeconds"].flatMap(Double.init) ?? 0,
            adRemovalOutcome: fields?["adRemovalOutcome"] ?? "disabled",
            adsMayRemain: fields?["adsMayRemain"] == "true",
            sourceTiming: fields?["timing"].flatMap(TranscriptTiming.init(rawValue:)) ?? transcript.timing,
            warning: fields?["warning"])
    }

    /// The job reports a short failure code. The journal and the listener get the
    /// same stop kinds and sentences as a stopped ad check on this Mac.
    private static func cloudAdsStop(_ code: String) -> (kind: String, sentence: String) {
        let reason: LabellerStopReason = switch code {
        case "unusable-answer", "reply-too-large", "prompt-too-large": .unusableAnswer
        case "refused", "ai-unavailable": .modelUnavailable
        default: .waitLimit
        }
        let sentence = code == "prompt-too-large"
            ? "The transcript was too large for ad finding." : reason.sentence(formatTime: { _ in "" })
        return (reason.kind, sentence)
    }

    private static func cloudSpellingFailureSentence(_ code: String) -> String {
        switch code {
        case "rate-limited": "The correction provider is temporarily rate limited"
        case "refused": "The selected correction model is unavailable"
        case "prompt-too-large": "The retained transcript is too large for correction"
        case "unusable-answer", "reply-too-large": "The provider returned an unusable correction reply"
        default: "A temporary correction provider problem occurred"
        }
    }
}
