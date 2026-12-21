import CryptoKit
import Foundation
import OSLog
import WiltedDomain
import WiltedLibrary

private let logger = Logger(subsystem: "com.zerodelta.wilted", category: "PreparationJournal")

/// Turns a downloaded episode into a prepared one: a transcript with real
/// timing, and audio with the advertisements removed.
///
/// Ordering is not arbitrary. Ads are found in the transcript, so the
/// transcript has to exist first; and cutting the audio invalidates every
/// timestamp after the first cut, so the cues are remapped onto the new file
/// before anything is stored. The revision identity follows the bytes: cut
/// audio is different audio, so it earns a new `RevisionID` and the transcript
/// binds to that one.

public actor PodcastPreparationPipeline {
    /// Manually bumped when the semantic preparation behavior changes. This is
    /// deliberately independent of the app or UI build number so a launch can
    /// identify old preparation results without invalidating unrelated work.
    public static let semanticVersion = "podcast-preparation-v17"
    /// Includes the external Python packages imported by the worker. The
    /// runtime itself now lives in this repository under `Producer/Runtime`,
    /// but `speech-stack` is still an editable dependency resolved outside it,
    /// so a constant-only fingerprint would miss a detector or transcription
    /// change made between app builds.
    public static let semanticFingerprintResolution = resolvedSemanticFingerprint()
    /// The sentinel a caller sees when resolution failed.
    ///
    /// Nothing durable may carry it. A stored outcome stamped `-unresolved`
    /// becomes false provenance the moment a real fingerprint resolves: the
    /// comparison then reads as semantic drift and invalidates work that was
    /// never stale. Every stamping site takes the optional resolution and
    /// omits the field instead, so this exists for display and for tests.
    public static let semanticFingerprint = semanticFingerprintResolution
        ?? semanticVersion + "-unresolved"

    /// Resolution off the launch path.
    ///
    /// `semanticFingerprintResolution` memory-maps the worker and hashes two
    /// Python source trees. It is a lazy `static let`, so whichever caller
    /// touches it first pays for it — and that caller used to be
    /// `WiltedMacApp.init`, on the main thread, before the first frame.
    /// Awaiting this instead moves the work to a utility thread while keeping
    /// the `static let` as the single source of the value, so it still runs
    /// exactly once and still returns exactly what the synchronous path does.
    public static func resolveSemanticFingerprintOffMainPath() async -> String? {
        await Task.detached(priority: .utility) { semanticFingerprintResolution }.value
    }

    /// Reprocessing-eligibility rules for `invalidateStalePodcastPreparations`.
    /// Starts empty: a fingerprint drift with no rule here invalidates
    /// nothing, so unrelated pipeline edits (comments, logging, a refactor
    /// with no output effect) never force a redownload or re-preparation.
    /// Add a rule only when a specific pipeline change actually makes prior
    /// output wrong.
    public static let invalidationRules: [PodcastPreparationInvalidationRule] = []

    public static func resolvedSemanticFingerprint(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let configuration = SubprocessPodcastPipelineRunner.Configuration.resolved(environment: environment)
        var hasher = SHA256()
        func include(_ value: String) {
            hasher.update(data: Data(value.utf8))
            hasher.update(data: Data([0]))
        }
        include(semanticVersion)
        guard let workerData = try? Data(contentsOf: configuration.workerURL, options: .mappedIfSafe) else {
            return nil
        }
        include("worker")
        hasher.update(data: workerData)

        let fileManager = FileManager.default
        let workerPackage = configuration.workerURL.deletingLastPathComponent()
            .appendingPathComponent("wilted_worker")
        if fileManager.fileExists(atPath: workerPackage.path) {
            var enumerationFailed = false
            guard let enumerator = fileManager.enumerator(
                at: workerPackage, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsPackageDescendants],
                errorHandler: { _, _ in
                    enumerationFailed = true
                    return false
                }
            ) else { return nil }
            var packageFiles: [URL] = []
            for case let url as URL in enumerator {
                if url.lastPathComponent == "__pycache__" {
                    enumerator.skipDescendants()
                    continue
                }
                guard url.pathExtension == "py" else { continue }
                do {
                    if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                        packageFiles.append(url)
                    }
                } catch {
                    enumerationFailed = true
                    break
                }
            }
            guard !enumerationFailed else { return nil }
            for url in packageFiles.sorted(by: { $0.path < $1.path }) {
                include(String(url.path.dropFirst(workerPackage.path.count + 1)))
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                hasher.update(data: data)
            }
        }

        guard let sourceRoot = configuration.pythonPath else { return nil }
        let speechSourceRoot = environment["WILTED_SPEECH_STACK_PYTHONPATH"]
            .map { URL(fileURLWithPath: $0) }
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Developer/Projects/speech-stack/src")
        let packageRoots = [
            (sourceRoot, sourceRoot.appendingPathComponent("wilted")),
            (speechSourceRoot, speechSourceRoot.appendingPathComponent("speech_stack"))
        ]
        var sourceFiles: [URL] = []
        for (_, root) in packageRoots {
            var enumerationFailed = false
            guard let enumerator = fileManager.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in
                    enumerationFailed = true
                    return false
                }
            ) else { return nil }
            var files: [URL] = []
            for case let url as URL in enumerator where url.pathExtension == "py" {
                do {
                    if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                        files.append(url)
                    }
                } catch {
                    enumerationFailed = true
                    break
                }
            }
            guard !enumerationFailed, !files.isEmpty else { return nil }
            sourceFiles.append(contentsOf: files)
        }
        sourceFiles.sort { $0.path < $1.path }
        for url in sourceFiles {
            let owningRoot = packageRoots.first { url.path.hasPrefix($0.0.path) }?.0 ?? sourceRoot
            include(String(url.path.dropFirst(owningRoot.path.count)))
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            hasher.update(data: data)
        }
        return "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A published transcript larger than this is not a transcript.
    public static let maximumTranscriptDocumentBytes = 8 * 1_024 * 1_024
    /// The detector was tuned against this exact aligned STT output. This is
    /// sent explicitly with the verified download hash so the worker cache
    /// cannot be reused by a different model or source revision.
    public static let alignedTranscriptModel = PodcastTranscriptionPrecision.sixteenBit.alignedTranscriptModel
    /// The logical 8-bit identity. It names the same checked-in speech request
    /// shape as the 16-bit one but selects the daemon's int8 load; the aligned
    /// cache and every refill decode keep the two apart by this name.
    public static let alignedTranscriptInt8Model = PodcastTranscriptionPrecision.eightBit.alignedTranscriptModel
    /// The pinned 4-bit Cohere speech-to-text identity and revision served by speech-stack.
    public static let alignedTranscriptCohereModel = PodcastTranscriptionModel.cohere2BQ4ModelID
    public static let alignedTranscriptCohereRevision = PodcastTranscriptionModel.cohere2BQ4Revision

    let store: LocalLibraryStore
    let runner: any PodcastPipelineRunning
    private let documentLoader: any PodcastFeedLoading
    let chapterLoader: any PodcastChapterDocumentLoading
    let workDirectory: URL
    let defaultPolicy: PodcastPreparationPolicySnapshot
    let now: @Sendable () -> Date
    let appVersion: String?
    /// What the journal records as the engine that ran. Always the current
    /// `semanticVersion` in the app; a test passes an older one to leave behind
    /// the journal an earlier engine would have written.
    let engineVersion: String
    /// Online labelling used to decide cuts when the remote route applies.
    /// Nil reads as the switch being off: an episode with ad removal on is not
    /// sent and keeps its original audio with the reason.
    let labelling: PodcastLabellingServices?
    let transcriptCorrectionPreferences: TranscriptCorrectionPreferences?
    let transcriptCorrectionSenderFactory: PodcastTranscriptCorrectionSenderFactory?
    let transcriptCorrectionLocalConfiguration: TranscriptSummaryService.Configuration?
    /// Per-pipeline test seam for the cloud correction wait only. Nil keeps the
    /// unchanged four-minute policy; local correction never uses this override.
    private var transcriptCorrectionCloudWaitOverride: Duration?

    var transcriptCorrectionCloudWait: Duration {
        transcriptCorrectionCloudWaitOverride ?? TranscriptCorrection.waitAfterCut
    }

    /// Narrows the cloud wait in tests without changing any global policy.
    func setTranscriptCorrectionCloudWaitForTesting(_ wait: Duration?) {
        transcriptCorrectionCloudWaitOverride = wait
    }

    public init(
        store: LocalLibraryStore,
        workDirectory: URL,
        runner: any PodcastPipelineRunning = SubprocessPodcastPipelineRunner(),
        documentLoader: any PodcastFeedLoading = URLSessionPodcastFeedLoader(),
        chapterLoader: any PodcastChapterDocumentLoading = PublicHTTPSPodcastChapterLoader(),
        removeAds: Bool = true,
        allowSpeechToText: Bool = true,
        transcriptionModel: PodcastTranscriptionModel = .parakeet,
        transcriptionPrecision: PodcastTranscriptionPrecision = .sixteenBit,
        now: @escaping @Sendable () -> Date = Date.init,
        appVersion: String? = PodcastPreparationBuildStamp.hostAppVersion(),
        engineVersion: String = PodcastPreparationPipeline.semanticVersion,
        labelling: PodcastLabellingServices? = nil,
        transcriptCorrectionPreferences: TranscriptCorrectionPreferences? = nil,
        transcriptCorrectionSenderFactory: PodcastTranscriptCorrectionSenderFactory? = nil,
        transcriptCorrectionLocalConfiguration: TranscriptSummaryService.Configuration? = nil
    ) {
        self.store = store
        self.runner = runner
        self.documentLoader = documentLoader
        self.chapterLoader = chapterLoader
        self.workDirectory = workDirectory
        self.defaultPolicy = PodcastPreparationPolicySnapshot(
            transcriptPolicy: allowSpeechToText ? .bestAvailable : .noLocalSTT,
            transcriptionModel: transcriptionModel,
            transcriptionPrecision: transcriptionPrecision,
            removeAds: removeAds
        )
        self.now = now
        self.appVersion = appVersion
        self.engineVersion = engineVersion
        self.labelling = labelling
        self.transcriptCorrectionPreferences = transcriptCorrectionPreferences
        self.transcriptCorrectionSenderFactory = transcriptCorrectionSenderFactory
        self.transcriptCorrectionLocalConfiguration = transcriptCorrectionLocalConfiguration
    }

    /// Whether the speech service answers right now: the worker's one-second probe through the
    /// same runner a preparation uses. Any failure to ask or to read the answer is "not up".
    public func probeSpeechService() async -> Bool {
        guard let request = try? JSONSerialization.data(withJSONObject: ["operation": "speech-probe"]),
              let reply = try? await runner.run(request: request, onProgress: { _ in }),
              let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return false }
        return object["ok"] as? Bool == true && object["speech"] as? String == "ok"
    }

    /// The journal key for one episode's preparation history.
    public static func requestID(for episodeID: ItemID) -> String { "podcast-prepare|" + episodeID.rawValue }

    /// Prepares a downloaded episode. The optional startup deferral callback runs
    /// after the journal drains and returns true only after parking its running generation.
    public func prepare(
        episodeID: ItemID,
        policy: PodcastPreparationPolicySnapshot? = nil,
        attempt: PreparationAttemptIdentity? = nil,
        replacesReadyAudio: Bool = false,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void = { _ in },
        deferStartupInterruption: (@Sendable (Date) async -> Bool)? = nil,
        onJournaled: @escaping @Sendable () async -> Void = {}
    ) async throws -> PodcastPreparationResult {
        try await store.requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        let policy = policy ?? defaultPolicy
        let requestID = Self.requestID(for: episodeID)
        // The journal is one attempt deep. Left in place, the previous
        // attempt's terminal row would report this one as finished before it
        // had started, and its stale stage rows would read as this run's.
        if attempt == nil {
            do {
                try await store.clearPreparationJournal(for: requestID)
            } catch {
                logger.error("Failed to clear preparation journal for \(requestID, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
        }
        let writes = JournalWrites()
        let correctionAttempt = TranscriptCorrectionAttempt()
        var correctionSummaryReported = false
        let report = reporter(writes: writes, episodeID: episodeID, requestID: requestID, attempt: attempt,
                              onStatus: onStatus, onJournaled: onJournaled)

        guard let episode = try await store.podcastEpisode(for: episodeID),
              let download = try await store.download(for: episodeID), download.status == .completed,
              let audioURL = download.localURL,
              FileManager.default.fileExists(atPath: audioURL.path),
              let stored = try await store.readyRevision(for: episodeID) else {
            await journalTerminal(episodeID: episodeID, requestID: requestID, attempt: attempt,
                                  error: PodcastPreparationError.episodeNotDownloaded, revisionID: nil,
                                  fingerprint: Self.semanticFingerprintResolution,
                                  alignedTranscriptModel: policy.alignedTranscriptModel)
            await onJournaled()
            throw PodcastPreparationError.episodeNotDownloaded
        }

        let route = await labelledAttemptRoute(episode: episode, policy: policy)
        let codeRevision = await runner.codeRevision()
        let attemptDigest = Self.policyDigest(policy, labelled: route.provenance)
        try await store.requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        let provenance = provenanceEvidence(sourceRevisionID: stored.revision.revisionID,
                                            sourceHash: stored.revision.contentHash, codeRevision: codeRevision,
                                            policyDigest: attemptDigest,
                                            alignedTranscriptModel: policy.alignedTranscriptModel)
        report(PodcastPreparationProgress(stage: "pipeline.start", detail: episode.title, evidence: provenance))
        do {
            let sourceChapters = try await chapterMarks(for: episode, audioURL: audioURL)
            try await store.requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
            // The prepared output exists before its revision record does.
            // Register it until this run is over so a concurrent sweep cannot
            // reclaim a synthesis that is still being written.
            let preparedURL = preparedAudioURL(for: audioURL)
            store.inFlightMedia.begin(preparedURL)
            defer { store.inFlightMedia.end(preparedURL) }
            let run = try await withTaskCancellationHandler {
                try await runPreparationWorker(
                    episode: episode, audioURL: audioURL, preparedURL: preparedURL,
                    sourceHash: stored.revision.contentHash, policy: policy, route: route,
                    deferral: replacesReadyAudio ? nil
                        : labelledDeferral(episodeID: episodeID, attempt: attempt, writes: writes),
                    correctionAttempt: correctionAttempt, allowsCorrectionOverlap: true, onStatus: report)
            } onCancel: {
                Task { await correctionAttempt.cancel() }
            }
            var payload = run.payload
            try await correctTranscriptBeforeCommit(
                &payload, episode: episode, attempt: correctionAttempt, onStatus: report)
            correctionSummaryReported = true
            if payload.droppedCueCount > 0 {
                let totalCues = payload.cues.count + payload.droppedCueCount
                report(PodcastPreparationProgress(
                    stage: "transcript.cues.dropped",
                    detail: "\(payload.droppedCueCount) of \(totalCues) transcript cues were malformed and left out"
                ))
            }
            report(Self.resultProgress(payload))
            for (index, ad) in payload.adSegments.enumerated() { report(Self.adProgress(ad, ordinal: index + 1)) }
            try await store.requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
            let result = try await commit(payload, episode: episode, download: download,
                                          downloadedRevision: stored.revision, audioURL: audioURL,
                                          policy: policy, labelledProvenance: run.labelledProvenance,
                                          sourceChapters: sourceChapters,
                                          onStatus: report)
            await writes.drain()
            await journalTerminal(episodeID: episodeID, requestID: requestID, attempt: attempt, error: nil,
                                  revisionID: result.revision.revisionID, summary: result.summary,
                                  fingerprint: Self.semanticFingerprintResolution,
                                  sourceRevisionID: stored.revision.revisionID,
                                  sourceHash: stored.revision.contentHash,
                                  sourceURL: audioURL,
                                  timeline: payload.timeline,
                                  codeRevision: codeRevision,
                                  policyDigest: attemptDigest,
                                  alignedTranscriptModel: policy.alignedTranscriptModel)
            await onJournaled()
            return result
        } catch let waiting as PodcastPreparationError where waiting.isLabellerWaiting {
            // The ticket is deferred and its generation stays open: no terminal row.
            await correctionAttempt.cancel()
            await correctionAttempt.awaitLocalCleanup()
            await reportInterruptedTranscriptCorrectionIfNeeded(
                attempt: correctionAttempt, alreadyReported: correctionSummaryReported, onStatus: report)
            await writes.drain()
            await onJournaled()
            throw waiting
        } catch {
            let failedAt = now()
            await correctionAttempt.cancel()
            await correctionAttempt.awaitLocalCleanup()
            await reportInterruptedTranscriptCorrectionIfNeeded(
                attempt: correctionAttempt, alreadyReported: correctionSummaryReported, onStatus: report)
            await writes.drain()
            if !Task.isCancelled, attempt != nil,
               !replacesReadyAudio,
               (error as? PodcastPreparationError) == .workerStartupInterrupted,
               let deferStartupInterruption, await deferStartupInterruption(failedAt) {
                await onJournaled()
                throw PodcastPreparationError.workerStartupWaiting
            }
            if !Task.isCancelled, (error as? PodcastPreparationError)?.isSpeechServiceWaitingFailure == true {
                // The service stayed down for the whole wait budget. That is not a failure of this
                // episode: park it with no failed journal row (like a labeller wait), or, for a run
                // that replaces Ready audio (W-INV-051: never parks), end it cancelled with that
                // audio kept.
                if replacesReadyAudio {
                    await journalTerminal(episodeID: episodeID, requestID: requestID, attempt: attempt,
                                          error: PodcastPreparationError.cancelled, revisionID: nil)
                    await onJournaled()
                    throw PodcastPreparationError.speechServiceWaiting
                }
                if let attempt, (try? await store.parkRunningWorkTicketForSpeechService(
                    subjectID: episodeID.rawValue, requestSequence: attempt.requestSequence,
                    attemptCount: attempt.attemptCount, at: Timestamp(failedAt))) != nil {
                    await onJournaled()
                    throw PodcastPreparationError.speechServiceWaiting
                }
            }
            let terminalError: any Error = Task.isCancelled ? CancellationError() : error
            await journalTerminal(episodeID: episodeID, requestID: requestID, attempt: attempt, error: terminalError, revisionID: nil,
                                  fingerprint: Self.semanticFingerprintResolution,
                                  sourceRevisionID: stored.revision.revisionID,
                                  sourceHash: stored.revision.contentHash,
                                  sourceURL: audioURL,
                                  codeRevision: codeRevision,
                                  policyDigest: attemptDigest,
                                  alignedTranscriptModel: policy.alignedTranscriptModel)
            await onJournaled()
            throw terminalError
        }
    }

    // MARK: Shared run steps

    /// Reports every status and journals progress for readers outside the run.
    /// Journalling must never be the thing that fails a preparation.
    func reporter(
        writes: JournalWrites, episodeID: ItemID, requestID: String, attempt: PreparationAttemptIdentity?,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void,
        onJournaled: @escaping @Sendable () async -> Void
    ) -> @Sendable (PodcastPreparationProgress) -> Void {
        let clock = now
        return { [weak self] progress in
            onStatus(progress)
            guard let self else { return }
            // Stamped here rather than inside the journal task: the write is
            // enqueued behind this actor and may not run until the run is
            // over, and an entry timestamped then would sort after the
            // terminal record it preceded.
            let emittedAt = Timestamp(clock())
            writes.enqueue(stage: progress.stage, at: emittedAt.date) { eventID in
                await self.journal(progress, eventID: eventID, at: emittedAt,
                                   for: episodeID, requestID: requestID, attempt: attempt)
                await onJournaled()
            }
        }
    }

    /// The run's provenance: which source bytes, which engine, which code.
    /// A field that is not known is omitted, because absent reads as "not
    /// recorded", which is true, where a sentinel would later read as a
    /// different pipeline.
    func provenanceEvidence(
        sourceRevisionID: RevisionID, sourceHash: String, codeRevision: String?,
        policyDigest: String? = nil, alignedTranscriptModel: String? = nil
    ) -> PreparationEvidence? {
        var fields = [
            "sourceRevisionID": sourceRevisionID.rawValue,
            "sourceHash": sourceHash,
            "engineVersion": engineVersion,
        ]
        if let appVersion { fields["appVersion"] = appVersion }
        if let codeRevision { fields["codeRevision"] = codeRevision }
        if let fingerprint = Self.semanticFingerprintResolution { fields["fingerprint"] = fingerprint }
        Self.attachPolicyDigest(policyDigest, to: &fields)
        // The precision label travels with the run, so a later reader can tell
        // which aligned model produced this attempt without decoding the cache.
        if let alignedTranscriptModel { fields["alignedTranscriptModel"] = alignedTranscriptModel }
        return try? PreparationEvidence(kind: LocalLibraryStore.pipelineProvenanceEvidenceKind, fields: fields)
    }

    // MARK: Journal

    func journal(
        _ progress: PodcastPreparationProgress, eventID: String, at emittedAt: Timestamp,
        for episodeID: ItemID, requestID: String, attempt: PreparationAttemptIdentity?
    ) async {
        let detail = progress.detail.isEmpty ? progress.stage : progress.detail
        guard let status = try? PreparationStatus(
            stage: progress.journalStage, detail: String(detail.prefix(1_024)),
            fraction: progress.fraction, cancellable: true, emittedAt: emittedAt, evidence: progress.evidence, attempt: attempt, step: progress.stage,
            executionName: progress.executionName,
            // A Cloud record keeps the job's request ID, so a Quit during execute still leaves it.
            requestID: progress.executionName == nil && !progress.stage.hasPrefix("cloud.")
                ? nil : progress.requestID?.uuidString.lowercased()
        ) else { return }
        do {
            try await store.record(preparation: PreparationJournalEntry(
                id: requestID + "|" + (attempt.map { $0.key + "|" } ?? "") + eventID, itemID: episodeID, requestID: requestID, status: status
            ))
        } catch {
            logger.error("Journal write failed for stage \(progress.stage, privacy: .public) event \(eventID, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
    }

    func journalTerminal(
        episodeID: ItemID, requestID: String, attempt: PreparationAttemptIdentity?, error: (any Error)?, revisionID: RevisionID?,
        summary: String? = nil, fingerprint: String? = nil,
        sourceRevisionID: RevisionID? = nil, sourceHash: String? = nil, sourceURL: URL? = nil,
        timeline: PreparationStatus.PreparationTimeline? = nil,
        codeRevision: String? = nil,
        policyDigest: String? = nil,
        alignedTranscriptModel: String? = nil
    ) async {
        let outcome: PreparationOutcome
        let producerError: ProducerError?
        if error == nil {
            outcome = .succeeded
            producerError = nil
        } else if error is CancellationError || (error as? PodcastPreparationError) == .cancelled {
            outcome = .cancelled
            producerError = nil
        } else {
            outcome = .failed
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error!)
            producerError = try? ProducerError(code: Self.errorCode(for: error!),
                                               message: String(message.prefix(1_024)), retryable: true,
                                               stage: "podcast-preparation")
        }
        let evidence = fingerprint.flatMap({ value in
            var fields = [
                "fingerprint": value,
                "sourceRevisionID": sourceRevisionID?.rawValue ?? "",
                "sourceHash": sourceHash ?? "",
                "engineVersion": engineVersion,
            ]
            if let appVersion { fields["appVersion"] = appVersion }
            if let codeRevision { fields["codeRevision"] = codeRevision }
            if let sourceURL, sourceURL.absoluteString.count <= 256 {
                fields["sourceURL"] = sourceURL.absoluteString
            }
            Self.attachPolicyDigest(policyDigest, to: &fields)
            if let alignedTranscriptModel { fields["alignedTranscriptModel"] = alignedTranscriptModel }
            return try? PreparationEvidence(kind: LocalLibraryStore.pipelineProvenanceEvidenceKind, fields: fields)
        })
        guard outcome != .failed || producerError != nil,
              let terminal = try? PreparationTerminalResult(outcome: outcome, revisionID: revisionID,
                                                            error: producerError),
              let status = try? PreparationStatus(
                stage: outcome == .succeeded ? .completed : (outcome == .cancelled ? .cancelled : .failed),
                detail: producerError?.message ?? (outcome == .succeeded ? (summary ?? "Prepared.") : "Cancelled."),
                cancellable: false, terminalResult: terminal, emittedAt: Timestamp(now()),
                evidence: evidence,
                timeline: outcome == .succeeded ? timeline : nil, attempt: attempt
              ) else { return }
        let eventID = "terminal"
        do {
            try await store.record(preparation: PreparationJournalEntry(
                id: requestID + "|" + (attempt.map { $0.key + "|" } ?? "") + eventID, itemID: episodeID, requestID: requestID, status: status
            ))
        } catch {
            logger.error("Journal write failed for stage \(status.stage.rawValue, privacy: .public) event \(eventID, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
    }

    private static func errorCode(for error: any Error) -> ProducerErrorCode {
        switch error as? PodcastPreparationError {
        case .episodeNotDownloaded: .invalidRequest
        case .workerUnavailable: .unsupported
        case .workerTimedOut: .timedOut
        case .malformedWorkerResponse: .protocolMismatch
        case .preparedAudioUnreadable: .outputInvalid
        case .cancelled: .cancelled
        default: .failed
        }
    }

    // MARK: Published transcript

    /// Fetches the feed's own timed transcript, if it publishes one.
    ///
    /// The fetch happens here rather than in the worker so the transport policy
    /// stays in one place: HTTPS only, bounded, and never handing a credentialed
    /// feed's URL to a second process. A failure is not an error -- it means the
    /// pipeline falls through to speech-to-text, which is the tier below it.
    func fetchPublishedTranscript(
        for episode: PodcastEpisode,
        onStatus: @escaping @Sendable (PodcastPreparationProgress) -> Void
    ) async -> [String: Any]? {
        guard let source = episode.timedTranscriptSource else { return nil }
        onStatus(PodcastPreparationProgress(stage: "transcript.published.fetch", detail: source.mediaType))
        do {
            let response = try await documentLoader.load(source.url, maximumBytes: Self.maximumTranscriptDocumentBytes)
            guard (200..<300).contains(response.statusCode),
                  let body = String(data: response.data, encoding: .utf8) ?? String(data: response.data, encoding: .isoLatin1) else {
                onStatus(PodcastPreparationProgress(stage: "transcript.published.unreadable",
                                                    detail: "status \(response.statusCode)"))
                return nil
            }
            var published: [String: Any] = ["url": source.url.absoluteString,
                                            "mediaType": source.mediaType,
                                            "body": body]
            if let language = source.languageCode { published["languageCode"] = language }
            return published
        } catch {
            onStatus(PodcastPreparationProgress(stage: "transcript.published.unreachable",
                                                detail: String(describing: error)))
            return nil
        }
    }

}
