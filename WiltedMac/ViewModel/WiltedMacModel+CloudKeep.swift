import AppKit
import Foundation
import WiltedDomain
import WiltedProducer

/// Saved consent for Google's Gemini to find ads and correct spelling inside a
/// Cloud prepare job. Without it the job still transcribes and delivers.
enum WiltedGoogleAIConsent {
    static let preferenceKey = "wilted.automation.googleAIConsent"
    static let askedPreferenceKey = "wilted.automation.googleAIConsentAsked"

    static func isSaved(in preferences: UserDefaults) -> Bool {
        preferences.bool(forKey: preferenceKey)
    }

    static func wasAsked(in preferences: UserDefaults) -> Bool {
        preferences.bool(forKey: askedPreferenceKey) || isSaved(in: preferences)
    }

    static func save(_ granted: Bool, in preferences: UserDefaults) {
        preferences.set(granted, forKey: preferenceKey)
        preferences.set(true, forKey: askedPreferenceKey)
    }

    static let title = "Use Google's Gemini for Google Cloud episodes?"
    static let confirmButtonTitle = "Allow Gemini"
    static let declineButtonTitle = "Not now"

    static func paragraphs(macProviderName: String) -> [String] {
        [
            "With Transcription on Google Cloud, Google's Gemini finds the ads and corrects spelling for episodes Google downloads, in place of \(macProviderName), the provider chosen for this Mac. This applies to all shows.",
            "Google receives the episode's transcript, title, and show notes. Name and spelling correction adds two charged requests per episode.",
            "Ad finding switches and per-show choices still apply. Episodes already on this Mac still use \(macProviderName).",
        ]
    }
}

/// The row state the Cloud tracker owns, reapplied over library reloads.
enum WiltedMacCloudPrepareRowState: Equatable, Sendable {
    case preparing(stage: String)
    case failed(String)
    case notPrepared
}

/// The fixed stage text one Cloud prepare row shows.
enum WiltedCloudPrepareStageText {
    static let starting = "Starting on Google"
    static let downloading = "On Google: downloading"
    static let transcribing = "On Google: transcribing"
    static let findingAds = "On Google: finding ads"
    static let finishing = "On Google: finishing"
    static let collecting = "Downloading finished episode"
    static let saving = "Saving"
    static let waitingForLimit = "Waiting for another Google run to settle"
    static let fallback = "On Google"

    /// Maps the job's own stage names to the owner-facing text.
    static func text(for stage: String?) -> String {
        switch stage {
        case "request": return starting
        case "downloading": return downloading
        case "chapters", "transcribing": return transcribing
        case "finding-ads", "spelling": return findingAds
        case "finishing": return finishing
        default: return fallback
        }
    }

    static let allRowStages: Set<String> = [
        starting, downloading, transcribing, findingAds, finishing, collecting, saving,
        waitingForLimit, fallback,
    ]

    /// Stages where Google owns the run and Wilted can safely be quit.
    static let workingOnGoogleStages: Set<String> = [
        starting, downloading, transcribing, findingAds, finishing, fallback,
    ]

    static let canQuitNote = "You can quit Wilted"
}

/// The plain failure sentence for one job failure code. No code ever reaches a row.
enum WiltedCloudPrepareFailureText {
    static let fallback = "Google could not prepare this episode."

    static func text(for code: String) -> String {
        if WiltedCloudPrepareFailure.thisMacCodes.contains(code) || code == "longer-than-stated" {
            return "This episode is longer than Google's preparation limit."
        }
        if WiltedCloudPrepareFailure.uploadPathCodes.contains(code) {
            if code.contains("ffmpeg") || code.contains("audio") || code.contains("duration")
                || code.contains("pcm") || code.contains("source") {
                return "Google could not read the episode's audio."
            }
            return "Google could not download the episode."
        }
        switch code {
        case "ai-unavailable", "refused", "temporary", "usage_invalid":
            return "Google's AI service is unavailable."
        case "transcription_failed", "transcription_timeout", "speech-episode-fault",
             "speech-service-waiting", "speech_alignment_unavailable", "speech_alignment_invalid":
            return "Google could not transcribe the episode."
        case "run-died", "run-timeout", "gone", "cloud-job-failed", "cloud-timeout":
            return "The Google run stopped before it finished."
        case "start-failed", "start-unknown", "claim_failed", "cloud-store-unavailable":
            return "The Google run could not start."
        case "cloud-image-changed":
            return "The Google job changed while it was preparing this episode."
        case "cloud-result-invalid", "result_too_large", "result_write_failed", "output_too_large",
             "rendered_audio_too_large", "cut-render-failed", "ffmpeg_encode_failed",
             "render_failed", "render_timeout", "ready_upload_failed", "ready_size_mismatch":
            return "Google could not finish this episode's audio."
        default:
            return fallback
        }
    }
}

/// The route one Keep takes, decided by one rule for every Keep path.
enum WiltedCloudKeepRoute {
    case local
    case cloud(WiltedCloudKeepDecision)
    /// The conditions chose Google, but the mark could not be built.
    case cloudMarkFailed
}

struct WiltedCloudKeepDecision {
    let requestID: String
    let policy: PodcastPreparationPolicySnapshot
    let policyData: Data
    let statedSeconds: TimeInterval?
}

extension WiltedMacModel {
    // MARK: The one Keep route rule

    /// Google prepares a Keep only when Transcription is Google Cloud with a
    /// valid configuration, the show's resolved policy allows automatic
    /// preparation, the episode has no completed download and no unfinished
    /// download claim, and it is not a book, report, removed, hidden, possible
    /// duplicate or held by a Cloud hand-back.
    func cloudKeepRoute(
        for episodeID: String, store: LocalLibraryStore, requiresAutoPrepare: Bool = true
    ) async -> WiltedCloudKeepRoute {
        await waitForCloudWithdrawal(of: episodeID)
        // A run already under way owns the episode whatever the setting says now,
        // so a second Keep never adds a download beside it.
        if let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: episodeID),
           ticket.state == .pending, let mark = ticket.cloudPreparationMark, let data = ticket.policySnapshot,
           let policy = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: data) {
            return .cloud(WiltedCloudKeepDecision(
                requestID: mark.requestID, policy: policy, policyData: data,
                statedSeconds: await cloudStatedSeconds(for: episodeID, store: store)))
        }
        guard automationSettings.transcriptionModel.isCloud,
              cloudTranscriptionConfiguration != nil,
              let itemID = try? ItemID(rawValue: episodeID),
              let episode = try? await store.podcastEpisode(for: itemID) else { return .local }
        if hiddenEpisodeIDs.contains(episodeID) { return .local }
        if let row = episodes.first(where: { $0.id == episodeID }) {
            if row.isAudiobook || row.isReport || row.removalKind != nil || row.retiredAt != nil {
                return .local
            }
            switch row.downloadState {
            case .completed, .queued, .downloading: return .local
            case .notDownloaded, .failed, .cancelled: break
            }
        }
        if let book = try? await store.audiobook(itemID), !book.isRemoved { return .local }
        if (try? await store.removalKind(for: itemID)) != nil { return .local }
        if !fixtureMode {
            guard let held = await refreshPossibleDuplicateHolds(from: store), !held.contains(episodeID)
            else { return .local }
            guard let state = try? await store.cloudPreparationImportState(for: itemID),
                  state == .none else { return .local }
        } else if automaticWorkIsHeld(episodeID) {
            return .local
        }
        if let download = try? await store.download(for: itemID) {
            switch download.status {
            case .completed, .queued, .downloading: return .local
            case .failed, .cancelled: break
            }
        }
        if let ticket = try? await store.workTicket(kind: .podcastDownload, subjectID: episodeID),
           !ticket.state.isTerminal { return .local }
        if requiresAutoPrepare {
            guard let feedPolicy = try? await store.feedAutomationPolicy(for: episode.feedID) else { return .local }
            let resolved = feedPolicy.resolved(using: EpisodeAdmissionService.globalDefaults(automationSettings))
            guard resolved.autoPrepare else { return .local }
        }
        let policy = Self.preparationPolicySnapshot(
            from: automationSettings, feedID: episode.feedID.rawValue, preferences: preferences,
            cloudConfigURL: cloudTranscriptionConfigURL)
        guard policy.transcriptionModel == .cloud, policy.cloudTranscription != nil else { return .local }
        guard podcastDownloadTasks[episodeID] == nil else { return .local }
        let requestID = UUID().uuidString.lowercased()
        // Provisional only: makeStart replaces both with cloudRequest's real marks.
        let provisional = PodcastCloudRequestMark(requestID: requestID, adFinding: .switchOff, spelling: .off)
        let marked = policy.withCloudRequest(provisional)
        guard marked.cloudRequest?.requestID == requestID,
              let data = try? JSONEncoder().encode(marked) else { return .cloudMarkFailed }
        let row = episodes.first(where: { $0.id == episodeID })
        return .cloud(WiltedCloudKeepDecision(
            requestID: requestID, policy: marked, policyData: data,
            statedSeconds: row?.sourceDurationSeconds ?? episode.durationSeconds))
    }

    // MARK: Starting and lifecycle

    func cloudPrepareTracker() -> WiltedCloudPrepareTracker {
        if let existing = cloudPrepareTrackerStorage { return existing }
        let directory = libraryURL.deletingLastPathComponent()
        let now: @Sendable () -> Date = cloudPrepareNowOverride ?? { Date() }
        let launcher: any WiltedCloudStartLaunching
        if let override = cloudPrepareLauncherOverride {
            launcher = override
        } else if fixtureMode || Self.hostsTests {
            launcher = WiltedCloudUnavailableStartLauncher()
        } else {
            launcher = WiltedCloudStartLauncher(stateDirectory: directory, now: now)
        }
        let host = cloudPrepareHostOverride ?? makeCloudPrepareHost()
        let tracker = WiltedCloudPrepareTracker(
            directory: directory, host: host, caps: automationSettings.cloudSpendCaps,
            launcher: launcher, now: now)
        cloudPrepareTrackerStorage = tracker
        return tracker
    }

    /// Starts only what the store saved: the pending ticket's own request ID,
    /// which is the older one when this Keep repeats an earlier one. False
    /// when the ticket holds nothing for Google.
    @discardableResult
    func startCloudPreparation(from ticket: WorkTicket?, statedSeconds: TimeInterval?) -> Bool {
        guard let ticket, ticket.kind == .podcastPreparation, ticket.state == .pending,
              let mark = ticket.cloudPreparationMark else { return false }
        if automationSettings.transcriptionModel.isCloud {
            presentGoogleAIConsentIfNeeded()
        }
        startCloudPreparation(
            episodeID: ticket.subjectID, requestID: mark.requestID, statedSeconds: statedSeconds)
        return true
    }

    // MARK: Google AI consent

    var isPresentingGoogleAIConsent: Bool {
        get { cloudKeep.isPresentingGoogleAIConsent }
        set { cloudKeep.isPresentingGoogleAIConsent = newValue }
    }

    var hasGoogleAIConsent: Bool {
        _ = cloudKeep.googleAIConsentRevision
        return WiltedGoogleAIConsent.isSaved(in: preferences)
    }

    /// Opens the one-time Gemini confirmation if it has never been answered.
    func presentGoogleAIConsentIfNeeded() {
        guard !isClosingTemporaryState,
              !WiltedGoogleAIConsent.wasAsked(in: preferences),
              !cloudKeep.isPresentingGoogleAIConsent else { return }
        cloudKeep.isPresentingGoogleAIConsent = true
    }

    /// Reopens the Gemini confirmation from Settings after "Not now".
    func reviewGoogleAIConsent() {
        guard !isClosingTemporaryState else { return }
        cloudKeep.isPresentingGoogleAIConsent = true
    }

    /// Saves Gemini consent without changing the selected transcription location.
    func confirmGoogleAIConsent() {
        WiltedGoogleAIConsent.save(true, in: preferences)
        cloudKeep.isPresentingGoogleAIConsent = false
        cloudKeep.googleAIConsentRevision &+= 1
    }

    /// Keeps Google Cloud for transcription only and suppresses repeat prompts.
    func declineGoogleAIConsent() {
        WiltedGoogleAIConsent.save(false, in: preferences)
        cloudKeep.isPresentingGoogleAIConsent = false
        cloudKeep.googleAIConsentRevision &+= 1
    }

    /// Starts one request at once. The tracker de-duplicates by request ID, and
    /// the task is tracked so a test or close can join it.
    func startCloudPreparation(episodeID: String, requestID: String, statedSeconds: TimeInterval?) {
        guard !isClosingTemporaryState else { return }
        if cloudPreparationOpenRequestIDs[episodeID] != requestID {
            cloudPreparationOpenRequestIDs[episodeID] = requestID
            setCloudPrepareRowState(.preparing(stage: WiltedCloudPrepareStageText.starting), for: episodeID)
        }
        let tracker = cloudPrepareTracker()
        trackCloudPreparationOperation {
            await tracker.start(episodeID: episodeID, requestID: requestID, statedSeconds: statedSeconds)
        }
    }

    func trackCloudPreparationOperation(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await operation()
            self?.cloudPreparationTasks[id] = nil
        }
        cloudPreparationTasks[id] = task
    }

    func waitForCloudPreparationOperationsForTesting() async {
        while true {
            let tasks = Array(cloudPreparationTasks.values)
            if tasks.isEmpty { break }
            for task in tasks { await task.value }
        }
    }

    /// Launch entry: resume saved tickets, then let the tracker poll.
    func beginCloudPreparationLifecycle() async {
        guard !isClosingTemporaryState, store != nil else { return }
        let tracker = cloudPrepareTracker()
        installCloudPrepareWakeObserver()
        await resumeCloudPreparationTickets()
        await resumeKeptRouteDownloads()
        await tracker.beginPolling()
    }

    func installCloudPrepareWakeObserver() {
        guard cloudPrepareWakeObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isClosingTemporaryState else { return }
                let tracker = self.cloudPrepareTracker()
                Task { await tracker.poll() }
            }
        }
        cloudPrepareWakeObserver = (center, token)
    }

    func stopCloudPreparationLifecycle() async {
        if let observer = cloudPrepareWakeObserver {
            observer.center.removeObserver(observer.token)
            cloudPrepareWakeObserver = nil
        }
        if let tracker = cloudPrepareTrackerStorage {
            await tracker.stop()
            cloudPrepareTrackerStorage = nil
        }
        cloudPrepareReloadTask?.cancel()
        cloudPrepareReloadTask = nil
    }

    // MARK: Saved ticket recovery

    /// Resumes every pending marked ticket after launch: a ledger entry means
    /// the tracker continues it; otherwise Cloud still selected starts it, and
    /// On this Mac turns it into a download and local preparation. An
    /// unreadable list is left for the next launch, never read as empty.
    func resumeCloudPreparationTickets() async {
        guard let store, !isClosingTemporaryState else { return }
        cloudKeep.resumeIsOwed = true
        let tickets: [(episodeID: ItemID, requestID: String, ticket: WorkTicket)]
        let entries: [WiltedCloudSpendEntry]
        do {
            tickets = try await store.cloudRequestTickets()
            entries = tickets.isEmpty ? [] : try await cloudSpendEntries()
        } catch { return }
        cloudKeep.resumeIsOwed = false
        for item in tickets {
            guard !isClosingTemporaryState, self.store === store else { return }
            await resumeCloudPreparation(
                episodeID: item.episodeID.rawValue, requestID: item.requestID, ticket: item.ticket,
                entries: entries, store: store)
        }
    }

    func cloudSpendEntries() async throws -> [WiltedCloudSpendEntry] {
        try await WiltedCloudSpendLedger(directory: libraryURL.deletingLastPathComponent())
            .entries(now: cloudPrepareNowOverride?() ?? Date())
    }

    func resumeCloudPreparation(
        episodeID: String, requestID: String, ticket: WorkTicket,
        entries: [WiltedCloudSpendEntry], store: LocalLibraryStore
    ) async {
        let row = episodes.first(where: { $0.id == episodeID })
        let removed: Bool
        do { removed = try await store.removalKind(for: ItemID(rawValue: episodeID)) != nil } catch { return }
        if removed || row?.removalKind != nil || row?.retiredAt != nil {
            await discardCloudPreparationIfMarked(for: episodeID, store: store)
            return
        }
        if let entry = entries.first(where: {
            $0.isPrepare && ($0.requestID == requestID || $0.restartPending == requestID)
        }) {
            if entry.discard == true {
                // The discard was saved, but not on the ticket.
                await cloudReport(episodeID: episodeID, requestID: requestID, state: .discarded)
                return
            }
            // A recorded failure whose hand-over never reached the ticket.
            if let code = entry.failure, entry.failing == nil, entry.restartPending == nil {
                await finishUnappliedCloudFailure(episodeID: episodeID, requestID: requestID, code: code)
            } else if cloudPreparationRowStates[episodeID] == nil {
                cloudPreparationOpenRequestIDs[episodeID] = requestID
                setCloudPrepareRowState(
                    .preparing(stage: WiltedCloudPrepareStageText.fallback), for: episodeID)
            }
            return
        }
        guard !automaticWorkIsHeld(episodeID) else { return }
        if automationSettings.transcriptionModel.isCloud {
            let stated = await cloudStatedSeconds(for: episodeID, store: store)
            startCloudPreparation(episodeID: episodeID, requestID: requestID, statedSeconds: stated)
        } else {
            await convertUnstartedCloudKeepToLocal(episodeID: episodeID, ticket: ticket, store: store)
        }
    }

    /// Runs still waiting for the Cloud limit never started, so choosing On this
    /// Mac moves them here. A run Google already has is left to finish.
    func moveWaitingCloudStartsToThisMac() async {
        guard let store, let tracker = cloudPrepareTrackerStorage else { return }
        for item in await tracker.takeWaitingStarts() {
            guard let ticket = try? await store.workTicket(kind: .podcastPreparation, subjectID: item.episodeID),
                  ticket.state == .pending, ticket.cloudPreparationMark?.requestID == item.requestID
            else { continue }
            if automationSettings.transcriptionModel.isCloud {
                // The owner changed back while this ran.
                startCloudPreparation(from: ticket, statedSeconds: item.reservedSeconds)
            } else {
                await convertUnstartedCloudKeepToLocal(episodeID: item.episodeID, ticket: ticket, store: store)
            }
        }
    }

    private func finishUnappliedCloudFailure(episodeID: String, requestID: String, code: String) async {
        switch WiltedCloudPrepareFailure.answer(for: code) {
        case .uploadPath:
            await cloudHandOver(episodeID: episodeID, requestID: requestID, route: .uploadPath)
        case .thisMac:
            await cloudHandOver(episodeID: episodeID, requestID: requestID, route: .thisMac)
        case .failed, .restartOnce:
            await cloudReport(episodeID: episodeID, requestID: requestID, state: .failed(code: code))
        }
    }

    /// A quit between a saved route and its download must not lose the episode.
    /// A queued or failed download already has its own recovery, but one that
    /// ended before the hand-over says nothing about the new request.
    func resumeKeptRouteDownloads() async {
        guard let store, !isClosingTemporaryState,
              let tickets = try? await store.workTickets() else { return }
        for ticket in tickets where ticket.kind == .podcastPreparation && ticket.state == .pending
            && ticket.keptPreparationRoute != nil {
            guard !isClosingTemporaryState, self.store === store,
                  podcastQueueIDs.contains(ticket.subjectID),
                  let episode = episodes.first(where: { $0.id == ticket.subjectID }),
                  podcastDownloadTasks[episode.id] == nil, isLiveEpisode(episode.id),
                  let itemID = try? ItemID(rawValue: ticket.subjectID) else { continue }
            do {
                if let download = try await store.download(for: itemID) {
                    guard download.status == .cancelled || download.status == .failed,
                          download.updatedAt < ticket.updatedAt else { continue }
                }
            } catch { continue }
            downloadEpisode(episode, automatic: true)
        }
    }

    func cloudStatedSeconds(for episodeID: String, store: LocalLibraryStore) async -> TimeInterval? {
        if let row = episodes.first(where: { $0.id == episodeID }) {
            return row.sourceDurationSeconds ?? row.durationSeconds
        }
        if let itemID = try? ItemID(rawValue: episodeID),
           let episode = try? await store.podcastEpisode(for: itemID) {
            return episode.durationSeconds
        }
        return nil
    }

    /// An unstarted marked ticket that finds On this Mac becomes one download
    /// and a local preparation with the current local policy.
    func convertUnstartedCloudKeepToLocal(
        episodeID: String, ticket: WorkTicket, store: LocalLibraryStore
    ) async {
        guard let data = ticket.policySnapshot,
              let saved = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: data),
              let mark = saved.cloudRequest, let policy = localPolicy(from: saved) else { return }
        await saveKeptRoute(
            policy.withKeptRoute(.local), processing: automationSettings.processingPolicy,
            over: ticket, requestID: mark.requestID, episodeID: episodeID, store: store)
    }

    /// The same choices, transcribed and labelled on this Mac.
    func localPolicy(from policy: PodcastPreparationPolicySnapshot) -> PodcastPreparationPolicySnapshot? {
        let local = policy.withCloudRequest(nil).resolvedForRun(
            transcriptionModel: automationSettings.transcriptionModel.podcastModel,
            precision: automationSettings.transcriptionPrecision.podcastPrecision,
            cloudTranscription: nil)
        return local.transcriptionModel == .cloud ? nil : local
    }

    func keptProcessingData(_ processing: WiltedAutomationProcessingPolicy) -> Data? {
        processing.isOffPeak
            ? Self.encodeOffPeakProcessingPolicy(processing, admittedAt: cloudPrepareNowOverride?() ?? Date())
            : try? JSONEncoder().encode(processing)
    }

    /// Replaces the ticket's saved policy with an unmarked one in one write,
    /// then gets its audio or runs it. Does nothing once the ticket no longer
    /// holds this request. The Keep already asked for a preparation, so Manual
    /// means now; only an Off-peak window can delay it.
    func saveKeptRoute(
        _ policy: PodcastPreparationPolicySnapshot, processing: WiltedAutomationProcessingPolicy,
        over ticket: WorkTicket, requestID: String, episodeID: String, store: LocalLibraryStore
    ) async {
        guard let itemID = try? ItemID(rawValue: episodeID) else { return }
        let sequence = nextPreparationSequence(after: ticket.requestSequence)
        guard let saved = try? await store.replaceCloudRequest(
            episodeID: itemID, requestID: requestID, with: policy,
            processingPolicy: keptProcessingData(processing == .manual ? .immediate : processing),
            requestSequence: sequence, at: Timestamp(cloudPrepareNowOverride?() ?? Date())),
            saved.requestSequence == sequence else { return }
        await proceedWithKeptRoute(episodeID: episodeID, sequence: sequence)
    }

    func proceedWithKeptRoute(episodeID: String, sequence: Int) async {
        cloudPreparationOpenRequestIDs.removeValue(forKey: episodeID)
        clearCloudPrepareRowState(for: episodeID)
        preparationFailureCauses[episodeID] = nil
        adoptAdmittedPreparation(sequence: sequence, for: episodeID)
        if !episodes.contains(where: { $0.id == episodeID }) { await reloadLibraryRows() }
        updateEpisode(episodeID) {
            if case .preparing = $0.preparationState { $0.preparationState = .notPrepared }
        }
        // A skipped episode still inside its Undo time keeps the route; Undo picks it up.
        guard !isClosingTemporaryState, isLiveEpisode(episodeID),
              let episode = episodes.first(where: { $0.id == episodeID }) else { return }
        if episode.downloadState == .completed {
            _ = await runSavedPreparationAfterDownload(for: episode)
        } else {
            downloadEpisode(episode, automatic: true)
        }
    }

    // MARK: Row state

    func setCloudPrepareRowState(_ state: WiltedMacCloudPrepareRowState?, for episodeID: String) {
        guard let state else {
            clearCloudPrepareRowState(for: episodeID)
            return
        }
        cloudPreparationRowGeneration &+= 1
        cloudPreparationRowStates[episodeID] = state
        switch state {
        case .preparing(let stage):
            updateEpisode(episodeID) { $0.preparationState = .preparing(stage: stage) }
        case .failed(let text):
            updateEpisode(episodeID) { $0.preparationState = .failed(text) }
            preparationFailureCauses[episodeID] = text
        case .notPrepared:
            updateEpisode(episodeID) { $0.preparationState = .notPrepared }
            preparationFailureCauses[episodeID] = nil
        }
    }

    func clearCloudPrepareRowState(for episodeID: String) {
        cloudPreparationRowGeneration &+= 1
        cloudPreparationRowStates.removeValue(forKey: episodeID)
    }
}

/// Fixture and unit-test launcher: never spawns a process.
struct WiltedCloudUnavailableStartLauncher: WiltedCloudStartLaunching {
    func newResultPath(requestID: String) throws -> URL { throw WiltedCloudStartLaunchError.unavailable }
    func launch(request: Data, resultPath: URL, requestID: String) throws -> WiltedCloudStartLaunch {
        throw WiltedCloudStartLaunchError.unavailable
    }
    func readResult(at url: URL) -> Data? { nil }
    func isProcessAlive(_ processID: Int32) -> Bool { false }
    func removeResult(at url: URL) {}
    func resultFiles() -> [URL] { [] }
    func cleanupLeftovers(activeRequestIDs: Set<String>, now: Date) {}
}
