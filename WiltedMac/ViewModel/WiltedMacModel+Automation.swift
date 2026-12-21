import Foundation
import Observation
import AppKit
import os
import WiltedLibrary

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

#if WILTED_CLOUDKIT_LIVE
import CloudKit
#endif

extension WiltedMacModel {
    /// Whether these launch arguments drive the app from a fixture.
    ///
    /// Static because the decision is needed before a model exists: the app
    /// consults it to decide whether to hand over the machine's Now Playing
    /// widget and media keys, and a fixture run must not get them.
    static func isFixtureLaunch(arguments: [String]) -> Bool {
        arguments.contains("--wilted-ui-fixture-article-flow")
            || arguments.contains("--wilted-ui-smoke")
            || arguments.contains("--wilted-ui-fixture-ready")
            || arguments.contains("--wilted-ui-fixture-playing")
            || arguments.contains("--wilted-ui-fixture-preparing")
            || arguments.contains("--wilted-ui-fixture-podcasts")
            || arguments.contains(larderDemoFlag)
            || arguments.contains("--wilted-ui-fixture-download-failure")
            || arguments.contains("--wilted-ui-fixture-long-transcript")
            || arguments.contains("--wilted-ui-fixture-subscription-intake-26")
    }

    /// Whether this process is running the unit tests.
    ///
    /// The unit-test host is the app bundle itself, so the model cannot tell a
    /// test run from a launch by argument alone; XCTest's own environment
    /// variable is the only thing that separates them.
    static var hostsTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

#if canImport(WiltedProducer)
    /// The audio backend this process should own.
    ///
    /// A UI fixture launch gets the scripted backend it has always had. A unit
    /// test host gets the real one with its output silenced, because the tests
    /// run inside this bundle and one that plays an episode plays it aloud on
    /// the owner's machine.
    static func playbackBackend(fixtureMode: Bool) -> any PlaybackBackend {
        if fixtureMode { return WiltedFixturePlaybackBackend() }
        if hostsTests { return WiltedSilentPlaybackBackend() }
        return AVAudioPlayerBackend()
    }
#endif

    static func clampPlaybackRate(_ value: Double) -> Double {
        PlaybackSpeeds.nearest(value, fallback: initialPlaybackRate)
    }

    /// Stores only a complete, current settings envelope for a later automation coordinator.
    func setAutomationSettings(_ settings: WiltedAutomationSettings) {
        guard settings.isValid, let data = try? JSONEncoder().encode(settings) else { return }
        let previous = automationSettings
        automationSettings = settings
        preferences.set(data, forKey: Self.automationSettingsPreferenceKey)
        if previous.processingPolicy != settings.processingPolicy
            || previous.reportEnabled != settings.reportEnabled || previous.reportTime != settings.reportTime {
            dailyScheduleSettingsChanged()
        }
#if canImport(WiltedProducer)
        if previous.skipSportsHeadlines != settings.skipSportsHeadlines
            || previous.skippedHeadlineWords != settings.skippedHeadlineWords {
            _ = headlineCatalogState.reconcileFilteredStories(userInitiated: true)
        }
        // Switching transcription model or precision never re-prepares anything
        // automatically; it only updates which already-prepared episodes offer
        // an explicit Prepare Again action.
        if (previous.transcriptionModel != settings.transcriptionModel
            || previous.transcriptionPrecision != settings.transcriptionPrecision),
           !isClosingTemporaryState, let store {
            let readEpoch = libraryReadEpoch
            libraryFollowUps.enqueue { [weak self] in
                guard let self, !self.isClosingTemporaryState else { return }
                await self.refreshEpisodesToPrepareAgain(from: store, readEpoch: readEpoch)
            }
        }
#endif
        // Turning an override on acts on the Larder the reader is looking at,
        // through the same bulk admission the matching Larder button uses.
        // Without this the setting would only ever affect later arrivals.
        if settings.downloadEverythingOnLarder, !previous.downloadEverythingOnLarder {
            downloadAllAvailableLarderEpisodes(automatic: true)
        }
        if settings.prepareEverythingDownloaded, !previous.prepareEverythingDownloaded {
            prepareAllDownloadedLarderEpisodes(automatic: true)
        }
    }

    /// Settings always replaces the complete validated envelope. Queued work
    /// picks up the Transcription setting when it starts running; its other
    /// admitted choices stay as they were queued.
    func updateAutomationSettings(_ update: (WiltedAutomationSettings) -> WiltedAutomationSettings) {
        setAutomationSettings(update(automationSettings))
    }

    func setTextScale(_ scale: WiltedTheme.TextScale) {
        textScale = scale
        preferences.set(scale.rawValue, forKey: Self.textScalePreferenceKey)
    }

    func setReadingFont(_ font: WiltedTheme.ReadingFont) {
        readingFont = font
        preferences.set(font.rawValue, forKey: Self.readingFontPreferenceKey)
    }

    func setContrast(_ contrast: WiltedTheme.Contrast) {
        self.contrast = contrast
        preferences.set(contrast.rawValue, forKey: Self.contrastPreferenceKey)
    }

    /// An absent or unrecognised value takes the default rather than the
    /// smallest step, so a preference written by a later version that named a
    /// step this one does not know does not silently shrink the window.
    static func loadTextScale(from preferences: UserDefaults) -> WiltedTheme.TextScale {
        guard let raw = preferences.string(forKey: textScalePreferenceKey),
              let scale = WiltedTheme.TextScale(rawValue: raw) else { return .large }
        return scale
    }

    /// An absent, unknown, or later-version face keeps the platform font, so a
    /// stale preference can never leave reading text unreadable.
    static func loadReadingFont(from preferences: UserDefaults) -> WiltedTheme.ReadingFont {
        guard let raw = preferences.string(forKey: readingFontPreferenceKey),
              let font = WiltedTheme.ReadingFont(rawValue: raw) else { return .system }
        return font
    }

    /// An absent or unknown value follows the platform, so a preference from a
    /// later build cannot strand this one in a palette it does not know.
    static func loadContrast(from preferences: UserDefaults) -> WiltedTheme.Contrast {
        guard let raw = preferences.string(forKey: contrastPreferenceKey),
              let contrast = WiltedTheme.Contrast(rawValue: raw) else { return .system }
        return contrast
    }

    static func loadAutomationSettings(from preferences: UserDefaults) -> WiltedAutomationSettings {
        guard let data = preferences.data(forKey: automationSettingsPreferenceKey),
              let settings = try? JSONDecoder().decode(WiltedAutomationSettings.self, from: data),
              settings.isValid else {
            return .defaults
        }
        return settings
    }

    // MARK: - App-open automation

    var lastAutomationRefreshAt: Date? {
        observedLastAutomationRefreshAt
    }

    /// The Feeds header's persisted success boundary. `nil` is intentionally
    /// presented as Never: cancellation and failure never write this value.
    var lastPodcastRefreshAt: Date? { lastAutomationRefreshAt }

    var lastPodcastRefreshText: String {
        guard let lastPodcastRefreshAt else { return "Never" }
        return lastPodcastRefreshAt.formatted(date: .abbreviated, time: .shortened)
    }

    func setLastAutomationRefresh(_ date: Date) {
        preferences.set(date, forKey: Self.lastAutomationRefreshPreferenceKey)
        automaticRefreshProblem = nil
        observedLastAutomationRefreshAt = date
    }

    private func setAutomationStatus(_ status: WiltedAutomationStatus) {
        automationStatus = status
    }

    /// How often an open window re-evaluates the policy.
    ///
    /// Coarse on purpose: the evaluation is a pure function of settings and a
    /// stored timestamp, and this exists only so a window left open overnight
    /// still notices the next due refresh.
    static let automationTickInterval: TimeInterval = 900

    /// How often to retry only downloads whose arrival flag list could not be
    /// read. This timer never scans work tickets or evaluates Off-peak policy.
    static let arrivalFlagRetryInterval: TimeInterval = 120

    /// How often playback progress is written to the store while audio runs.
    ///
    /// Progress was persisted only on an explicit transport press or a clean
    /// quit, so anything that ended the process without one -- an installer
    /// replacing the app, a force quit, a crash, a power loss -- rewound the
    /// listener to wherever they last pressed a button. Ten seconds bounds
    /// what such an exit can cost. It is a local store write, and only an
    /// article's checkpoint is queued for sync, so the tick does not touch
    /// CloudKit.
    static let playbackCheckpointInterval: TimeInterval = 10

    /// Evaluates this launch, then resumes last session's claims.
    ///
    /// Sequential (`WiltedAutomationCoordinator.launch`), and started only once
    /// the library has loaded. The coordinator runs one pass at a time, so
    /// firing both concurrently would drop one, and resuming a claim before
    /// `episodes` is populated would fault every recovered download. The
    /// refresh goes first so a due one never waits behind resumed downloads.
    func startAutomationOnLaunch() {
#if canImport(WiltedProducer)
        guard !isClosingTemporaryState, !fixtureMode, let coordinator = automationCoordinator() else { return }
        automationTask = Task { await coordinator.launch() }
#endif
    }

    /// Starts the open-window tick. Idempotent, so repeated scene callbacks are
    /// harmless.
    func startAutomationTicker(
        interval: TimeInterval = WiltedMacModel.automationTickInterval,
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
#if canImport(WiltedProducer)
        guard !isClosingTemporaryState, !fixtureMode, automationTicker == nil, store != nil else { return }
        let token = notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil,
                                                   queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.runAutomation(trigger: .openWindowTick) }
        }
        automationWakeObserver = (notificationCenter, token)
        automationTicker = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return
                }
                self?.runAutomation(trigger: .openWindowTick)
            }
        }
#endif
    }

    func stopAutomationTicker() {
#if canImport(WiltedProducer)
        removeAutomationWakeObserver()
        automationTicker?.cancel()
        automationTicker = nil
#endif
    }

    /// Whether the open-window tick is live. Read by tests, because the scene
    /// stops the ticker when the app is hidden and has to start it again on the
    /// way back, and nothing else makes that visible.
    var automationTickerIsRunning: Bool {
#if canImport(WiltedProducer)
        automationTicker != nil
#else
        false
#endif
    }

    /// Retries only the bounded set of downloads whose flag list was unreadable
    /// at arrival. Off-peak work is admitted only by the daily schedule clock.
    func startArrivalFlagRetryTicker(interval: TimeInterval = WiltedMacModel.arrivalFlagRetryInterval) {
#if canImport(WiltedProducer)
        guard !isClosingTemporaryState, !fixtureMode, !arrivalPreparationsAwaitingFlagList.isEmpty,
              arrivalPreparationRetryTicker == nil, store != nil else { return }
        arrivalPreparationRetryTicker = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return
                }
                guard let self else { return }
                guard !self.arrivalPreparationsAwaitingFlagList.isEmpty else {
                    self.stopArrivalFlagRetryTicker()
                    return
                }
                await self.retryArrivalPreparationsAwaitingFlagList()
                if self.arrivalPreparationsAwaitingFlagList.isEmpty {
                    self.stopArrivalFlagRetryTicker()
                    return
                }
            }
        }
#endif
    }

    func stopArrivalFlagRetryTicker() {
#if canImport(WiltedProducer)
        arrivalPreparationRetryTicker?.cancel()
        arrivalPreparationRetryTicker = nil
#endif
    }

    /// Read by tests: hidden mode retains only targeted arrival retries.
    var arrivalFlagRetryTickerIsRunning: Bool {
#if canImport(WiltedProducer)
        arrivalPreparationRetryTicker != nil
#else
        false
#endif
    }

    /// Starts the playback progress tick. Idempotent.
    ///
    /// Deliberately not stopped when the app loses focus, unlike the
    /// automation tick: audio keeps running with the window closed, and that
    /// is precisely when nothing else is checkpointing.
    func startPlaybackCheckpointTicker(interval: TimeInterval = WiltedMacModel.playbackCheckpointInterval) {
#if canImport(WiltedProducer)
        guard !isClosingTemporaryState, !fixtureMode, playbackCheckpointTicker == nil, store != nil else { return }
        playbackCheckpointTicker = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                } catch {
                    return
                }
                await self?.checkpointPlaybackIfAdvancing()
            }
        }
#endif
    }

    func stopPlaybackCheckpointTicker() {
#if canImport(WiltedProducer)
        playbackCheckpointTicker?.cancel()
        playbackCheckpointTicker = nil
#endif
    }

    var playbackCheckpointTickerIsRunning: Bool {
#if canImport(WiltedProducer)
        playbackCheckpointTicker != nil
#else
        false
#endif
    }

    /// One tick. Writes only while the engine is actually advancing, so a
    /// paused or finished item does not rewrite the same row every interval.
    func checkpointPlaybackIfAdvancing() async {
#if canImport(WiltedProducer)
        guard let playback, playback.liveIsPlaying else { return }
        do {
            try await playback.checkpoint()
            await refreshLifetimeStatistics()
        } catch {
            // A later checkpoint remains available; the log keeps the cause.
            let context = playback.itemID.map { episodeLogContext($0.rawValue) } ?? "episode=none"
            Self.playbackLog.error(
                "Playback checkpoint failed: \(context, privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
        }
#endif
    }

    /// Evaluates the automation policy and runs one pass if it is due.
    ///
    /// Called when the window opens and on the open-window tick. Both go through
    /// the same coordinator, so the policy is decided in one place rather than
    /// at each call site.
    func runAutomation(trigger: WiltedAutomationTrigger) {
#if canImport(WiltedProducer)
        guard !isClosingTemporaryState, !fixtureMode, let coordinator = automationCoordinator() else { return }
        automationTask = Task { await coordinator.run(trigger: trigger) }
#endif
    }

    /// Stops the pass in flight. Claims stay durable and the next launch
    /// reconciles them, so stopping loses no eligibility.
    func cancelAutomation() {
#if canImport(WiltedProducer)
        let coordinator = automation
        automationTask?.cancel()
        automationTask = nil
        Task { await coordinator?.cancel() }
        automationStatus = .cancelled
#endif
    }

    /// The synchronous half used by model deinitialization. It only cancels;
    /// `waitForAutomationForTemporaryState` supplies the awaited close path.
    func cancelAutomationForTemporaryState() {
#if canImport(WiltedProducer)
        removeAutomationWakeObserver()
        automationTask?.cancel()
        automationTicker?.cancel()
        arrivalPreparationRetryTicker?.cancel()
        playbackCheckpointTicker?.cancel()
#endif
        stopDailyScheduleClock()
    }

    func waitForAutomationForTemporaryState() async {
#if canImport(WiltedProducer)
        let task = automationTask
        let ticker = automationTicker
        let arrivalRetryTicker = arrivalPreparationRetryTicker
        let checkpointTicker = playbackCheckpointTicker
        await task?.value
        await ticker?.value
        await arrivalRetryTicker?.value
        await checkpointTicker?.value
        await automation?.cancel()
        automationTask = nil
        automationTicker = nil
        arrivalPreparationRetryTicker = nil
        playbackCheckpointTicker = nil
#endif
    }

    /// Deterministic test seam; production does not wait on this task.
    func waitForAutomation() async {
#if canImport(WiltedProducer)
        await automationTask?.value
#endif
    }

#if canImport(WiltedProducer)
    private func automationCoordinator() -> WiltedAutomationCoordinator? {
        if let automation { return automation }
        guard store != nil else { return nil }
        let coordinator = WiltedAutomationCoordinator(
            operations: .init(
                enabledFeedURLs: { [weak self] in
                    guard let self else { return [] }
                    return try await self.automationFeedURLs()
                },
                refreshFeed: { [weak self] url, limit in
                    guard let self else { return [] }
                    return try await self.automaticRefresh(url, claimingNewest: limit)
                },
                startDownload: { [weak self] episodeID in
                    guard let self else { return }
                    try await self.startClaimedDownload(episodeID, automatic: true)
                },
                unfinishedClaims: { [weak self] in
                    guard let self else { return [] }
                    return try await self.unfinishedAutomationClaims()
                }
            ),
            settings: { [weak self] in await self?.automationSettings ?? .defaults },
            lastRefreshSuccess: { [weak self] in await self?.lastAutomationRefreshAt },
            recordRefreshSuccess: { [weak self] date in await self?.setLastAutomationRefresh(date) },
            report: { [weak self] status in await self?.setAutomationStatus(status) },
            refreshFailure: { [weak self] failure in await self?.recordAutomaticRefreshFailure(failure) },
            refreshActivity: .init(
                begin: { [weak self] in await self?.beginAutomaticFeedRefresh() ?? false },
                end: { [weak self] in await self?.finishAutomaticFeedRefresh() }
            ),
            sleep: { [weak self] seconds in
                guard let self else { return }
                try await self.prepareAgainRetrySleep(seconds)
            }
        )
        automation = coordinator
        return coordinator
    }

    /// Shows an automatic pass's feed loop in Feeds, unless a manual refresh
    /// already owns it: the pass then skips its refresh. A manual refresh
    /// started during an automatic one still runs, and Feeds reads both.
    func beginAutomaticFeedRefresh() -> Bool {
        guard podcastRefreshTask == nil else { return false }
        automaticFeedRefreshInFlight = true
        return true
    }

    func endAutomaticFeedRefresh() {
        automaticFeedRefreshInFlight = false
    }

    /// Ends the pass with the one library read its quiet feeds put off, so a pass over many
    /// feeds decodes the library once rather than once per feed. The read runs in its own task:
    /// a stopped pass still shows what the feeds before the stop saved.
    func finishAutomaticFeedRefresh() async {
        if automaticFeedRefreshReloadPending {
            automaticFeedRefreshReloadPending = false
            await Task { [weak self] in
                guard let self, let store = self.store else { return }
                await self.reloadLibraryRows()
                guard !self.isClosingTemporaryState, self.store === store,
                      let dismissed = try? await self.loadDismissedEpisodes(from: store) else { return }
                self.dismissedEpisodes = dismissed
            }.value
        }
        endAutomaticFeedRefresh()
    }

    private func removeAutomationWakeObserver() {
        if let observer = automationWakeObserver { observer.center.removeObserver(observer.token) }
        automationWakeObserver = nil
    }

    /// Names the feed that failed, because the pass still refreshes the others. Only a lost
    /// connection or an unreadable feed list is reported as the whole refresh not finishing.
    func recordAutomaticRefreshFailure(_ failure: WiltedAutomationRefreshFailure) {
        let error = failure.error
        let offline = (error as? PodcastFeedClientError) == .offline ||
            (error as? URLError).map { [.notConnectedToInternet, .networkConnectionLost].contains($0.code) } == true
        guard !offline, let feed = failure.feed else {
            let cause = offline ? "no internet connection" : "the feed list could not be read"
            automaticRefreshProblem = "Automatic refresh could not finish (\(cause))"
            return
        }
        // Never the URL: a private feed's address can carry its token.
        let name = subscriptions.first { $0.feedURL == feed }?.title ?? feed.host ?? "A feed"
        if failure.failedFeeds > 1 {
            let others = failure.failedFeeds - 1
            automaticRefreshProblem = "\(name) and \(others) other feed\(others == 1 ? "" : "s") could not be read"
        } else {
            let refused = [.invalidResponse(401), .invalidResponse(403)].contains(error as? PodcastFeedClientError)
            automaticRefreshProblem = "\(name) could not be read" + (refused ? " (the site refused access)" : "")
        }
    }

    func unfinishedAutomationClaims() async throws -> [String] {
        guard let store else { throw CancellationError() }
        // A flagged episode's claim waits for the owner's answer. A list that cannot be read
        // recovers nothing this pass; the next pass asks again.
        guard let held = await refreshPossibleDuplicateHolds(from: store) else { return [] }
        let unfinished = try await store.unfinishedPodcastDownloads().map(\.episodeID.rawValue)
        // `.queued`/`.downloading` (unfinished) and `.failed`/`.retryable`
        // (resumable) are disjoint statuses, but a `Set` costs nothing and
        // means a future status change here can't silently double-claim.
        let resumable = try await store.resumablePodcastDownloads().map(\.episodeID.rawValue)
        return Self.keptDownloadClaims(Set(unfinished + resumable), queueIDs: podcastQueueIDs)
            .filter { !held.contains($0) }
    }

    /// Only Keep grants authority to resume a durable download claim. This
    /// leaves claims created by the retired automatic-download policy inert
    /// while still recovering an interrupted download for a Larder episode.
    static func keptDownloadClaims(_ claims: Set<String>, queueIDs: [String]) -> [String] {
        let kept = Set(queueIDs)
        return claims.filter(kept.contains).sorted()
    }

    /// Wraps a terminal (or cancelled/not-found) download failure so
    /// `withRetries` never retries it and `drain` treats it as one claim
    /// done, not the automation pass stopping. `underlying` is kept for
    /// whatever wants the original reason; nothing on the automation path
    /// currently reads it.
    struct WiltedAutomationNonRetryableDownloadFailure: Error, WiltedAutomationNonRetryable {
        let underlying: PodcastDownloadCoordinatorError
    }

#endif
}
