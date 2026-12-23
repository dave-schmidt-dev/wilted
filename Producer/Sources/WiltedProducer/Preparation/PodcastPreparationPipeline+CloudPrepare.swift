import Foundation
import WiltedDomain

extension PodcastPreparationPipeline {
    static let cloudLabelledRunProvenance = LabelledRunProvenance(
        route: "remote", modelID: "gemini-helium", level: "low",
        promptVersion: EpisodeLabeller.promptVersion, provider: "google-cloud"
    )

    /// Swaps a pending ticket's Cloud request ID from `old` to `new` in one store call.
    @discardableResult
    public func rebindCloudRequest(
        episodeID: ItemID, old: String, new: String,
        policy: PodcastPreparationPolicySnapshot, at: Timestamp
    ) async throws -> Bool {
        try await store.rebindCloudRequest(episodeID: episodeID, old: old, new: new, policy: policy, at: at)
    }

    @discardableResult
    public func rebindCloudRequest(
        episodeID: ItemID, old: String, new: String, policy: PodcastPreparationPolicySnapshot
    ) async throws -> Bool {
        try await store.rebindCloudRequest(
            episodeID: episodeID, old: old, new: new, policy: policy, at: Timestamp(now()))
    }

    /// Decodes a `cloud-collect` success answer, runs spelling and chapter rules,
    /// moves the audio into the library media folder, and commits everything atomically.
    public func saveCloudResult(
        episodeID: ItemID, requestID: String, answer: Data,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void = { _ in },
        onJournaled: @escaping @Sendable () async -> Void = {}
    ) async throws -> PodcastPreparationResult {
        // The received file is this call's to remove on every exit, unless a record
        // names it. One place does it so no refusal can leak a large audio file.
        let receivedAudioURL = Self.peekAudioURL(in: answer)
        do {
            let result = try await collectAndSaveCloudResult(
                episodeID: episodeID, requestID: requestID, answer: answer,
                onStatus: onStatus, onJournaled: onJournaled)
            await removeUnreferencedFile(receivedAudioURL)
            return result
        } catch {
            await removeUnreferencedFile(receivedAudioURL)
            throw error
        }
    }

    private func collectAndSaveCloudResult(
        episodeID: ItemID, requestID: String, answer: Data,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void,
        onJournaled: @escaping @Sendable () async -> Void
    ) async throws -> PodcastPreparationResult {
        guard PodcastCloudRequestMark.isLowercaseUUID(requestID) else {
            throw PodcastCloudSaveError.malformed
        }

        // Check the ticket and request ID first so a late result does no work.
        guard let ticket = try await store.workTicket(
            kind: .podcastPreparation, subjectID: episodeID.rawValue
        ), let snapshotData = ticket.policySnapshot else {
            throw PodcastCloudSaveError.superseded
        }
        if PodcastPreparationPolicySnapshot.hasUnreadableCloudRequest(in: snapshotData) {
            throw PodcastCloudSaveError.malformed
        }
        guard let ticketPolicy = try? JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: snapshotData
        ), let mark = ticketPolicy.cloudRequest, mark.requestID == requestID else {
            throw PodcastCloudSaveError.superseded
        }

        if ticket.state == .succeeded {
            if let stored = try await store.readyRevision(for: episodeID),
               let transcript = try await store.latestTranscript(for: episodeID),
               transcript.revisionID == stored.revision.revisionID {
                return try await storedCloudPreparationResult(
                    episodeID: episodeID, ticket: ticket, stored: stored, transcript: transcript)
            }
            throw PodcastCloudSaveError.superseded
        }
        guard ticket.state == .pending, ticketPolicy.transcriptionModel == .cloud else {
            throw PodcastCloudSaveError.superseded
        }

        do {
            try await store.requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        } catch {
            throw PodcastCloudSaveError.superseded
        }
        let preflight = try await store.cloudSavePreflight(for: episodeID)
        guard preflight.isKept, !preflight.hasReadyOrCompletedMedia, let episode = preflight.episode else {
            throw PodcastCloudSaveError.superseded
        }

        let collected = try Self.parseCollectedAnswer(
            answer, expectedRequestID: requestID,
            expectedImageDigest: ticketPolicy.transcriptionModelRevision)

        return try await commitCollectedCloudAnswer(
            collected, episode: episode, ticket: ticket, ticketPolicy: ticketPolicy,
            mark: mark, requestID: requestID, onStatus: onStatus, onJournaled: onJournaled)
    }

    private func commitCollectedCloudAnswer(
        _ collected: CollectedCloudAnswer, episode: PodcastEpisode, ticket: WorkTicket,
        ticketPolicy: PodcastPreparationPolicySnapshot, mark: PodcastCloudRequestMark,
        requestID: String, onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void,
        onJournaled: @escaping @Sendable () async -> Void
    ) async throws -> PodcastPreparationResult {
        var movedFinalURL: URL?
        var registeredFinalURL: URL?
        do {
            let episodeID = episode.itemID
            let attempt = try PreparationAttemptIdentity(
                requestSequence: ticket.requestSequence, attemptCount: max(1, ticket.attemptCount))
            let journalRequestID = Self.requestID(for: episodeID)
            let recorder = CloudJournalRecorder(
                episodeID: episodeID, requestID: journalRequestID, attempt: attempt,
                now: now, onStatus: onStatus)

            let sourceHash = "sha256:" + collected.sourceSHA256
            let outputHash = "sha256:" + collected.outputSHA256
            let attrs = try? FileManager.default.attributesOfItem(atPath: collected.audioURL.path)
            guard FileManager.default.fileExists(atPath: collected.audioURL.path),
                  let fileSize = (attrs?[.size] as? NSNumber)?.int64Value,
                  fileSize == collected.outputByteCount,
                  try Self.contentHash(of: collected.audioURL) == outputHash else {
                throw PodcastCloudSaveError.malformed
            }

            let sourceRevisionID = try await store.resolvePodcastRevision(itemID: episodeID, contentHash: sourceHash)
            let revisionID = try await store.resolvePodcastRevision(itemID: episodeID, contentHash: outputHash)

            let labelledProvenance: LabelledRunProvenance? =
                mark.adFinding == .requested ? Self.cloudLabelledRunProvenance : nil
            let attemptDigest = Self.policyDigest(ticketPolicy, labelled: labelledProvenance)
            let codeRevision = await runner.codeRevision()

            recorder.emit(PodcastPreparationProgress(
                stage: "pipeline.start", detail: episode.title,
                evidence: provenanceEvidence(
                    sourceRevisionID: sourceRevisionID, sourceHash: sourceHash, codeRevision: codeRevision,
                    policyDigest: attemptDigest, alignedTranscriptModel: ticketPolicy.alignedTranscriptModel)))

            var payload = try buildCloudPayload(
                collected: collected, mark: mark, policy: ticketPolicy, onStatus: recorder.emit)
            try await applyCloudSpelling(
                &payload, mark: mark, spelling: collected.spelling, episode: episode, onStatus: recorder.emit)
            let sourceChapters = try await chapterMarks(for: episode) { collected.chapters }
            Self.reportWorkerResults(payload, onStatus: recorder.emit)

            let finalURL = store.mediaDirectory
                .appendingPathComponent("PodcastAudio", isDirectory: true)
                .appendingPathComponent(episodeID.rawValue, isDirectory: true)
                .appendingPathComponent(revisionID.rawValue + ".mp3")
            store.inFlightMedia.begin(finalURL)
            registeredFinalURL = finalURL

            if try await stageCloudAudio(from: collected.audioURL, to: finalURL, expectedHash: outputHash) {
                movedFinalURL = finalURL
                try DurableFile.persist(finalURL)
            }

            let savedAt = Timestamp(now())
            let duration = payload.audioChanged
                ? (payload.durationSeconds ?? max(0.001, collected.audioSeconds - payload.removedSeconds))
                : (payload.durationSeconds ?? collected.audioSeconds)
            let revision = try AudioRevision(
                itemID: episodeID, revisionID: revisionID, durationSeconds: duration,
                byteCount: collected.outputByteCount, contentHash: outputHash,
                mediaType: "audio/mpeg", createdAt: savedAt, schemaVersion: 3)
            let download = try PodcastDownload(
                episodeID: episodeID, status: .completed, bytesReceived: collected.outputByteCount,
                expectedByteCount: collected.outputByteCount, localURL: finalURL,
                contentHash: outputHash, updatedAt: savedAt)
            let transcript = try Self.transcript(
                from: payload, itemID: episodeID, revisionID: revisionID, updatedAt: savedAt)
            let outcome = Self.makePreparationOutcome(
                episodeID: episodeID, revisionID: revisionID, policy: ticketPolicy,
                labelledProvenance: labelledProvenance, producedAt: savedAt)
            let stats = Self.lifetimeStatistics(
                payload: payload, sourceRevisionID: sourceRevisionID,
                sourceDurationSeconds: collected.audioSeconds, revisionID: revisionID)
            let result = PodcastPreparationResult(
                revision: revision, mediaURL: finalURL, transcript: transcript,
                adSegments: payload.adSegments, removedSeconds: payload.removedSeconds,
                adRemovalOutcome: payload.adRemovalOutcome, adsMayRemain: payload.adsMayRemain,
                sourceTiming: payload.sourceTiming, warning: payload.warning)
            if let terminal = makeSucceededTerminalEntry(
                episodeID: episodeID, requestID: journalRequestID, attempt: attempt,
                revisionID: revisionID, summary: result.summary, sourceRevisionID: sourceRevisionID,
                sourceHash: sourceHash, timeline: payload.timeline, codeRevision: codeRevision,
                policyDigest: attemptDigest, alignedTranscriptModel: ticketPolicy.alignedTranscriptModel,
                emittedAt: savedAt) {
                recorder.append(terminal)
            }

            try await store.saveCloudPrepared(
                requestID: requestID, revision: revision, mediaURL: finalURL,
                transcript: transcript, download: download, outcome: outcome,
                lifetimeStatistics: stats, journalEntries: recorder.snapshot(), at: savedAt)
            store.inFlightMedia.end(finalURL)
            registeredFinalURL = nil

            // The job returns no keep intervals for audio it did not change, and an
            // empty map would drop every chapter of an episode that has no other source.
            let chapterIntervals = payload.keepIntervals.isEmpty && !payload.audioChanged
                ? [PodcastKeepInterval(startSeconds: 0, endSeconds: duration, outputStartSeconds: 0)]
                : payload.keepIntervals
            await savePreparedChapterMarks(
                sourceChapters, for: episodeID, revisionID: revisionID, keepIntervals: chapterIntervals)
            await onJournaled()
            return finish(payload, revision: revision, mediaURL: finalURL, transcript: transcript, onStatus: onStatus)
        } catch {
            if let registeredFinalURL { store.inFlightMedia.end(registeredFinalURL) }
            if let movedFinalURL { await store.deleteMediaIfUnreferenced([movedFinalURL]) }
            throw error
        }
    }

    private func stageCloudAudio(from sourceURL: URL, to finalURL: URL, expectedHash: String) async throws -> Bool {
        if sourceURL.standardizedFileURL == finalURL.standardizedFileURL { return false }
        let manager = FileManager.default
        try manager.createDirectory(at: finalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: finalURL.path) {
            if (try? Self.contentHash(of: finalURL)) == expectedHash { return false }
            guard (try? await store.isMediaURLReferenced(finalURL)) == false else {
                throw PodcastPreparationError.preparedAudioUnreadable
            }
            try manager.removeItem(at: finalURL)
        }
        try manager.moveItem(at: sourceURL, to: finalURL)
        return true
    }

    private func removeUnreferencedFile(_ url: URL?) async {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        // A failed lookup keeps the file: deleting referenced audio cannot be undone.
        guard (try? await store.isMediaURLReferenced(url)) == false else { return }
        if store.inFlightMedia.isInFlight(url) { return }
        try? FileManager.default.removeItem(at: url)
    }
}
