import CryptoKit
import Foundation
import WiltedDomain

extension PodcastPreparationPipeline {
    // MARK: Commit

    func commit(
        _ payload: WorkerPayload,
        episode: PodcastEpisode,
        download: PodcastDownload,
        downloadedRevision: AudioRevision,
        audioURL: URL,
        policy: PodcastPreparationPolicySnapshot,
        labelledProvenance: LabelledRunProvenance? = nil,
        sourceChapters: [PodcastChapterMark] = [],
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async throws -> PodcastPreparationResult {
        if payload.adRemovalOutcome == "uncertain" || payload.warning != nil {
            guard URL(fileURLWithPath: payload.audioPath).resolvingSymlinksInPath().standardizedFileURL
                    == audioURL.resolvingSymlinksInPath().standardizedFileURL,
                  try Self.contentHash(of: audioURL) == downloadedRevision.contentHash else {
                throw PodcastPreparationError.malformedWorkerResponse("uncertain result changed the original audio path")
            }
        }
        guard payload.audioChanged else {
            let savedAt = Timestamp(now())
            let transcript = try Self.transcript(from: payload, itemID: episode.itemID,
                                                 revisionID: downloadedRevision.revisionID,
                                                 updatedAt: savedAt)
            let outcome = Self.makePreparationOutcome(
                episodeID: episode.itemID, revisionID: downloadedRevision.revisionID,
                policy: policy, labelledProvenance: labelledProvenance, producedAt: savedAt)
            let lifetimeStatistics = Self.lifetimeStatistics(
                payload: payload, sourceRevisionID: downloadedRevision.revisionID,
                sourceDurationSeconds: downloadedRevision.durationSeconds,
                revisionID: downloadedRevision.revisionID)
            try await store.saveReadyRevision(downloadedRevision, mediaURL: audioURL, transcript: transcript,
                                              outcome: outcome, lifetimeStatistics: lifetimeStatistics)
            await savePreparedChapterMarks(sourceChapters, for: episode.itemID,
                                           revisionID: downloadedRevision.revisionID,
                                           keepIntervals: payload.keepIntervals)
            return finish(payload, revision: downloadedRevision, mediaURL: audioURL,
                          transcript: transcript, onStatus: onStatus)
        }

        onStatus(PodcastPreparationProgress(stage: "audio.publish", detail: "storing prepared audio"))
        let preparedURL = URL(fileURLWithPath: payload.audioPath)
        guard FileManager.default.fileExists(atPath: preparedURL.path),
              let attributes = try? FileManager.default.attributesOfItem(atPath: preparedURL.path),
              let byteCount = attributes[.size] as? Int64, byteCount > 0 else {
            throw PodcastPreparationError.preparedAudioUnreadable
        }
        let hash = try Self.contentHash(of: preparedURL)
        let revisionID = try await store.resolvePodcastRevision(
            itemID: episode.itemID,
            contentHash: hash
        )
        // Prefer what the worker measured on the cut file; fall back to
        // subtraction only when the probe could not run.
        let duration = payload.durationSeconds
            ?? max(0.001, downloadedRevision.durationSeconds - payload.removedSeconds)
        let finalURL = try await store.readyRevision(for: episode.itemID, revisionID: revisionID)?.mediaURL
            ?? audioURL.deletingLastPathComponent()
                .appendingPathComponent(revisionID.rawValue + "." + audioURL.pathExtension)
        // The final file exists before its revision record does. Register it
        // until the commit lands so a sweep cannot reclaim a prepared revision
        // that is still being published.
        store.inFlightMedia.begin(finalURL)
        defer { store.inFlightMedia.end(finalURL) }
        if finalURL != preparedURL {
            if FileManager.default.fileExists(atPath: finalURL.path) {
                guard try Self.contentHash(of: finalURL) == hash else {
                    throw PodcastPreparationError.preparedAudioUnreadable
                }
                try FileManager.default.removeItem(at: preparedURL)
            } else {
                try FileManager.default.moveItem(at: preparedURL, to: finalURL)
            }
        }
        let savedAt = Timestamp(now())
        let revision = try AudioRevision(itemID: episode.itemID, revisionID: revisionID,
                                         durationSeconds: duration, byteCount: byteCount,
                                         contentHash: hash, mediaType: downloadedRevision.mediaType,
                                         createdAt: savedAt, schemaVersion: 3)
        let prepared = try PodcastDownload(episodeID: episode.itemID, status: .completed,
                                           bytesReceived: byteCount, expectedByteCount: byteCount,
                                           localURL: finalURL, contentHash: hash,
                                           updatedAt: savedAt)
        let transcript = try Self.transcript(from: payload, itemID: episode.itemID, revisionID: revisionID,
                                             updatedAt: savedAt)
        let carried = try await carriedPlayback(from: downloadedRevision, to: revision,
                                                keeps: payload.keepIntervals, silence: payload.silenceTrims,
                                                duration: duration)
        let outcome = Self.makePreparationOutcome(
            episodeID: episode.itemID, revisionID: revisionID,
            policy: policy, labelledProvenance: labelledProvenance, producedAt: savedAt)
        let lifetimeStatistics = Self.lifetimeStatistics(
            payload: payload, sourceRevisionID: downloadedRevision.revisionID,
            sourceDurationSeconds: downloadedRevision.durationSeconds,
            revisionID: revision.revisionID)
        try await store.replaceReadyRevision(
            revision,
            mediaURL: finalURL,
            transcript: transcript,
            download: prepared,
            superseding: downloadedRevision.revisionID,
            outcome: outcome,
            carrying: carried,
            lifetimeStatistics: lifetimeStatistics
        )
        await savePreparedChapterMarks(sourceChapters, for: episode.itemID,
                                       revisionID: revision.revisionID,
                                       keepIntervals: payload.keepIntervals)
        // Only now is the outcome durable, so only now is the original safe to
        // reclaim: a crash before this point leaves it in place for a retry to
        // find again, and a crash after it leaves an idempotent no-op.
        await reclaimSupersededPodcastAudio(at: audioURL, keeping: finalURL)
        return finish(payload, revision: revision, mediaURL: finalURL, transcript: transcript, onStatus: onStatus)
    }

    /// Builds the durable outcome record for one completed preparation.
    static func makePreparationOutcome(
        episodeID: ItemID,
        revisionID: RevisionID,
        policy: PodcastPreparationPolicySnapshot,
        labelledProvenance: LabelledRunProvenance?,
        producedAt: Timestamp
    ) -> PodcastPreparationOutcome {
        PodcastPreparationOutcome(
            episodeID: episodeID, revisionID: revisionID,
            policyDigest: Self.policyDigest(policy, labelled: labelledProvenance),
            pipelineFingerprint: Self.semanticFingerprintResolution,
            semanticVersion: Self.semanticVersion, producedAt: producedAt
        )
    }

    /// Deterministic lifetime statistics for one prepared episode so a later
    /// run over the same source or revision never double-counts.
    static func lifetimeStatistics(
        payload: WorkerPayload,
        sourceRevisionID: RevisionID,
        sourceDurationSeconds: Double,
        revisionID: RevisionID
    ) -> [LifetimeStatisticContribution] {
        var contributions = [LifetimeStatisticContribution(
            id: LifetimeStatisticEventID.podcastAudioProcessed(sourceRevisionID: sourceRevisionID),
            kind: .audioProcessed,
            seconds: sourceDurationSeconds
        )]
        if payload.adRemovalOutcome == "cut", payload.audioChanged,
           payload.removedSeconds.isFinite, payload.removedSeconds > 0 {
            contributions.append(LifetimeStatisticContribution(
                id: LifetimeStatisticEventID.podcastAdRemoved(revisionID: revisionID),
                kind: .confirmedAdTimeRemoved,
                seconds: payload.removedSeconds
            ))
        }
        return contributions
    }

    /// Emits the dropped-cue warning, worker result summary and per-ad spans.
    static func reportWorkerResults(
        _ payload: WorkerPayload,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) {
        if payload.droppedCueCount > 0 {
            let totalCues = payload.cues.count + payload.droppedCueCount
            onStatus(PodcastPreparationProgress(
                stage: "transcript.cues.dropped",
                detail: "\(payload.droppedCueCount) of \(totalCues) transcript cues were malformed and left out"
            ))
        }
        onStatus(Self.resultProgress(payload))
        for (index, ad) in payload.adSegments.enumerated() {
            onStatus(Self.adProgress(ad, ordinal: index + 1))
        }
    }

    /// Builds a terminal succeeded journal row carrying provenance and timeline.
    func makeSucceededTerminalEntry(
        episodeID: ItemID, requestID: String, attempt: PreparationAttemptIdentity,
        revisionID: RevisionID, summary: String, sourceRevisionID: RevisionID, sourceHash: String,
        timeline: PreparationStatus.PreparationTimeline, codeRevision: String?,
        policyDigest: String, alignedTranscriptModel: String, emittedAt: Timestamp
    ) -> PreparationJournalEntry? {
        let evidence = Self.semanticFingerprintResolution.flatMap { value -> PreparationEvidence? in
            var fields = [
                "fingerprint": value, "sourceRevisionID": sourceRevisionID.rawValue,
                "sourceHash": sourceHash, "engineVersion": engineVersion,
            ]
            if let appVersion { fields["appVersion"] = appVersion }
            if let codeRevision { fields["codeRevision"] = codeRevision }
            Self.attachPolicyDigest(policyDigest, to: &fields)
            fields["alignedTranscriptModel"] = alignedTranscriptModel
            return try? PreparationEvidence(kind: LocalLibraryStore.pipelineProvenanceEvidenceKind, fields: fields)
        }
        guard let terminal = try? PreparationTerminalResult(outcome: .succeeded, revisionID: revisionID, error: nil),
              let status = try? PreparationStatus(
                stage: .completed, detail: summary, cancellable: false,
                terminalResult: terminal, emittedAt: emittedAt, evidence: evidence,
                timeline: timeline, attempt: attempt) else { return nil }
        return PreparationJournalEntry(
            id: "\(requestID)|\(attempt.key)|terminal", itemID: episodeID, requestID: requestID, status: status)
    }

    /// Deletes a superseded episode's source audio once its replacement is
    /// durable. Safe to call more than once, and safe to call when the file
    /// was already removed by an earlier, interrupted attempt.
    private func reclaimSupersededPodcastAudio(at audioURL: URL, keeping finalURL: URL) async {
        guard audioURL != finalURL else { return }
        await store.deleteMediaIfUnreferenced([audioURL])
    }

    /// Attaches a bounded policy digest to journal evidence fields.
    static func attachPolicyDigest(_ digest: String?, to fields: inout [String: String]) {
        guard let digest, !digest.isEmpty, digest.count <= 256 else { return }
        fields["policyDigest"] = digest
    }

    /// Folds the self-promotion choice in only when on, so every outcome
    /// prepared without it keeps the digest it was stored with. A remote
    /// labelled outcome also folds the route, model, level and prompt version;
    /// a local outcome's digest is unchanged.
    public static func policyDigest(
        _ policy: PodcastPreparationPolicySnapshot,
        labelled: LabelledRunProvenance? = nil
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(policy.transcriptPolicy.rawValue.utf8))
        hasher.update(data: Data([0, policy.removeAds ? 1 : 0]))
        switch policy.transcriptionModel {
        case .parakeet:
            // 16-bit is the legacy default, so its digest stays what it always was.
            // An 8-bit outcome carries a distinct digest, which labels it as another
            // precision without making every existing preparation look stale.
            if policy.transcriptionPrecision == .eightBit {
                hasher.update(data: Data([0]) + Data("transcriptionPrecision8Bit".utf8))
            }
        case .cohere2BQ4:
            // Cohere is fixed Q4 regardless of Parakeet precision and binds the pinned revision.
            let marker = "transcriptionModel:\(PodcastTranscriptionModel.cohere2BQ4ModelID):"
                + (policy.transcriptionModelRevision ?? "")
            hasher.update(data: Data([0]) + Data(marker.utf8))
        case .cloud:
            // Cloud is a distinct model identity and binds the admitted image digest.
            let marker = "transcriptionModel:\(PodcastTranscriptionModel.cloudModelID):"
                + (policy.transcriptionModelRevision ?? "")
            hasher.update(data: Data([0]) + Data(marker.utf8))
        }
        if policy.removeSelfPromotion { hasher.update(data: Data([0]) + Data("removeSelfPromotion".utf8)) }
        if policy.evenOutVoiceLoudness { hasher.update(data: Data([0]) + Data("evenOutVoiceLoudness".utf8)) }
        if let labelled {
            hasher.update(data: Data([0]) + Data("labelledRoute".utf8))
            hasher.update(data: Data(labelled.route.utf8))
            hasher.update(data: Data([0]) + Data(labelled.provider.utf8))
            hasher.update(data: Data([0]) + Data(labelled.modelID.utf8))
            hasher.update(data: Data([0]) + Data(labelled.level.utf8))
            hasher.update(data: Data([0]) + Data(labelled.promptVersion.utf8))
        }
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Moves a saved listening position onto the prepared audio.
    ///
    /// A position inside a removed advertisement has nowhere to land, so it is
    /// dropped rather than guessed at. One inside a shortened pause resumes
    /// where the speech does; anything else keeps its place in the content
    /// the listener was actually hearing.
    private func carriedPlayback(
        from previous: AudioRevision,
        to revision: AudioRevision,
        keeps: [PodcastKeepInterval],
        silence: [Range<Double>],
        duration: Double
    ) async throws -> PlaybackState? {
        guard let existing = try await store.playbackState(for: previous.itemID, revisionID: previous.revisionID),
              let mapped = PodcastKeepInterval.map(existing.positionSeconds, through: keeps,
                                                   silence: silence) else { return nil }
        return try PlaybackState(
            itemID: revision.itemID, revisionID: revision.revisionID, sessionID: existing.sessionID,
            sequence: existing.sequence + 1, positionSeconds: min(mapped, duration),
            durationSeconds: duration, completed: existing.completed, intent: existing.intent,
            deviceID: existing.deviceID, updatedAt: Timestamp(now())
        )
    }

    func finish(
        _ payload: WorkerPayload,
        revision: AudioRevision,
        mediaURL: URL,
        transcript: Transcript,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) -> PodcastPreparationResult {
        onStatus(PodcastPreparationProgress(
            stage: "pipeline.complete",
            detail: payload.warning ?? "\(payload.adSegments.count) advertisements, \(payload.cues.count) cues",
            fraction: 1
        ))
        return PodcastPreparationResult(revision: revision, mediaURL: mediaURL, transcript: transcript,
                                        adSegments: payload.adSegments, removedSeconds: payload.removedSeconds,
                                        adRemovalOutcome: payload.adRemovalOutcome, adsMayRemain: payload.adsMayRemain,
                                        sourceTiming: payload.sourceTiming, warning: payload.warning)
    }

    static func resultProgress(_ payload: WorkerPayload) -> PodcastPreparationProgress {
        var fields = [
            "audioChanged": payload.audioChanged ? "true" : "false",
            "advertisements": String(payload.adSegments.count),
            "removedSeconds": String(format: "%.3f", payload.removedSeconds),
            "cues": String(payload.cues.count), "timing": payload.sourceTiming.rawValue
        ]
        fields.merge(payload.adAuditDiagnostics) { _, diagnostic in diagnostic }
        fields["adRemovalOutcome"] = payload.adRemovalOutcome
        fields["adsMayRemain"] = payload.adsMayRemain ? "true" : "false"
        if let loudness = payload.audioLoudness {
            for key in ["inputIntegratedLufs", "inputTruePeakDbtp", "outputIntegratedLufs",
                        "outputTruePeakDbtp", "targetIntegratedLufs", "truePeakCeilingDbtp"] {
                if let value = loudness[key] { fields["loudness.\(key)"] = String(format: "%.2f", value) }
            }
        }
        if let reason = payload.audioLoudnessSkippedReason {
            fields["loudness.skippedReason"] = reason
        }
        if let warning = payload.warning { fields["warning"] = String(warning.prefix(256)) }
        // Kept apart from `removedSeconds`, which counts advertisements only.
        let silenceSeconds = payload.silenceTrims.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        var pauses = ""
        if !payload.silenceTrims.isEmpty {
            fields["silenceRemovedSeconds"] = String(format: "%.3f", silenceSeconds)
            pauses = String(format: " · %.1fs of pauses removed", silenceSeconds)
        }
        let evidence = try? PreparationEvidence(kind: "worker-result", fields: fields)
        return PodcastPreparationProgress(stage: "pipeline.result",
                                          detail: payload.warning
                                            ?? payload.audioLoudnessSkippedReason.map { "Voice leveling skipped (\($0))" }
                                            ?? "audio \(payload.audioChanged ? "changed" : "unchanged") · \(payload.adSegments.count) ads · \(payload.cues.count) cues" + pauses,
                                          evidence: evidence)
    }

    static func adProgress(_ ad: PodcastAdSegment, ordinal: Int) -> PodcastPreparationProgress {
        func clock(_ seconds: Double) -> String {
            // The worker result is external input. Do not trap while trying to
            // narrate a malformed timestamp in its durable audit record.
            guard seconds.isFinite, seconds >= 0, seconds <= 7 * 24 * 60 * 60 else { return "unknown" }
            let total = Int(seconds.rounded())
            return String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
        }
        // Worker labels are external input. Keep the evidence valid and the
        // user-facing detail useful when a malformed label is unexpectedly long.
        let label: String
        if ad.label.isEmpty {
            label = "unknown label"
        } else if ad.label.count > 256 {
            label = String(ad.label.prefix(253)) + "..."
        } else {
            label = ad.label
        }
        let evidence = try? PreparationEvidence(kind: "advertisement", fields: [
            "ordinal": String(ordinal), "startSeconds": String(format: "%.3f", ad.startSeconds),
            "endSeconds": String(format: "%.3f", ad.endSeconds), "label": label,
            "confidence": String(format: "%.4f", ad.confidence), "removalKind": ad.kind
        ])
        let confidence: String
        if ad.confidence.isFinite, (0...1).contains(ad.confidence) {
            confidence = "\(Int((ad.confidence * 100).rounded()))%"
        } else {
            confidence = "unknown confidence"
        }
        return PodcastPreparationProgress(stage: "ads.detect.span.\(ordinal)",
                                          detail: "\(clock(ad.startSeconds))–\(clock(ad.endSeconds)) · \(label) · \(confidence)",
                                          evidence: evidence)
    }

    /// Builds the durable transcript, degrading rather than failing.
    ///
    /// An episode whose transcript is too large to carry is still a prepared
    /// episode with its advertisements removed; recording `oversized` says so
    /// truthfully, where throwing would discard the audio work as well.
    static func transcript(
        from payload: WorkerPayload,
        itemID: ItemID,
        revisionID: RevisionID,
        updatedAt: Timestamp
    ) throws -> Transcript {
        func unavailable(_ availability: TranscriptAvailability) throws -> Transcript {
            try Transcript(itemID: itemID, revisionID: revisionID, availability: availability,
                           languageCode: payload.languageCode, updatedAt: updatedAt)
        }
        guard let text = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return try unavailable(.absent)
        }
        guard text.utf8.count <= Transcript.maximumTextUTF8Bytes else { return try unavailable(.oversized) }
        let cues = payload.cues.isEmpty ? nil : payload.cues
        do {
            return try Transcript(itemID: itemID, revisionID: revisionID, availability: .available,
                                  text: text, languageCode: payload.languageCode,
                                  timing: cues == nil ? .none : payload.timing, cues: cues,
                                  updatedAt: updatedAt)
        } catch {
            // The text fits and the cues do not. Keeping the words and dropping
            // the timing is strictly better than keeping neither.
            return try Transcript(itemID: itemID, revisionID: revisionID, availability: .available,
                                  text: text, languageCode: payload.languageCode, updatedAt: updatedAt)
        }
    }

    func preparedAudioURL(for audioURL: URL) -> URL {
        workDirectory.appendingPathComponent("prepared-" + audioURL.lastPathComponent)
    }

    static func contentHash(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_024 * 1_024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
