import Foundation
import OSLog

#if canImport(WiltedProducer)
import WiltedProducer

@MainActor
protocol WiltedMacScheduleClockDriving: AnyObject {
    func start()
    func stop()
    func settingsChanged()
}

extension WiltedScheduleClock: WiltedMacScheduleClockDriving {}

/// Owns scheduled GUI work without retaining the model while the clock waits.
@MainActor
final class WiltedMacScheduleController {
    typealias SettingsProvider = @MainActor () -> WiltedAutomationSettings
    typealias EventHandler = @MainActor (WiltedScheduleClock.Event) async -> Void
    typealias ClockFactory = @MainActor (
        @escaping SettingsProvider, @escaping EventHandler
    ) -> any WiltedMacScheduleClockDriving
    typealias Now = @MainActor () -> Date
    typealias ScheduledReportRunner = @MainActor (Date) async -> Void

    private weak var model: WiltedMacModel?
    private let clockFactory: ClockFactory
    private let now: Now
    private let scheduledReportRunner: ScheduledReportRunner?
    private var pendingOpening: Date?
    private var didStart = false
    private let injectedReadiness: WiltedWindowReadinessCoordinator?
    private var productionReadiness: WiltedWindowReadinessCoordinator?
    private let logger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Schedule")

    private lazy var clock: any WiltedMacScheduleClockDriving = clockFactory(
        { [weak self] in self?.model?.automationSettings ?? .defaults },
        { [weak self] event in await self?.deliver(event) }
    )

    init(model: WiltedMacModel, now: @escaping Now = { Date() },
         scheduledReportRunner: ScheduledReportRunner? = nil,
         readiness: WiltedWindowReadinessCoordinator? = nil,
         clockFactory: @escaping ClockFactory = { settings, fire in
             WiltedScheduleClock(settings: settings, fire: fire)
         }) {
        self.model = model
        self.now = now
        self.scheduledReportRunner = scheduledReportRunner
        self.injectedReadiness = readiness
        self.clockFactory = clockFactory
    }

    /// The readiness engine, or nil in a unit-test host or fixture, where no
    /// live probe may run unless a test installs its own.
    private func readiness(for model: WiltedMacModel) -> WiltedWindowReadinessCoordinator? {
        if let injectedReadiness { return injectedReadiness }
        guard !WiltedMacModel.hostsTests, !model.fixtureMode else { return nil }
        if let productionReadiness { return productionReadiness }
        let coordinator = WiltedWindowReadinessCoordinator.production(
            directory: model.libraryURL.deletingLastPathComponent(), preferences: model.preferences
        )
        productionReadiness = coordinator
        return coordinator
    }

    /// The live progress of a running readiness check, for the Preparing view.
    var readinessProgress: WiltedWindowReadinessProgress? {
        injectedReadiness?.progress ?? productionReadiness?.progress
    }

    /// The coordinator behind the Preparing page's Next window card. Check
    /// now and the restored stored result share the scheduled checks' one
    /// engine, live progress and alert opt-in; nil where no probe may run.
    var preparingReadiness: WiltedWindowReadinessCoordinator? {
        guard let model else { return nil }
        return readiness(for: model)
    }

    var pendingOpeningForTesting: Date? { pendingOpening }

    func start() {
        guard let model, !model.isClosingTemporaryState else { return }
        clock.start()
        didStart = true
    }

    func stop() {
        guard didStart else { return }
        clock.stop()
        didStart = false
        // A quit never waits on a check: cancel it and let it fail closed.
        injectedReadiness?.cancelAll()
        productionReadiness?.cancelAll()
    }

    func settingsChanged() {
        if didStart { clock.settingsChanged() }
        guard let model, isReady(model), !model.isClosingTemporaryState else { return }
        Task { [weak self] in await self?.recheckDueReport() }
    }

    func becameActive() {
        guard let model, isReady(model), !model.isClosingTemporaryState else { return }
        Task { [weak self] in await self?.recheckDueReport() }
    }

    func libraryDidBecomeReady() async {
        await reconcileReadyState()
    }

    private func deliver(_ event: WiltedScheduleClock.Event) async {
        guard let model, !model.isClosingTemporaryState else { return }
        switch event {
        case let .preWindow(opening):
            guard isUpcomingOpening(opening, for: model, at: now()),
                  let readiness = readiness(for: model) else { return }
            _ = await readiness.runBeforeWindow(
                opening: opening, settings: model.automationSettings, now: now()
            )
        case let .offPeak(opening):
            guard isCurrentOpening(opening, for: model, at: now()) else { return }
            guard isReady(model) else {
                pendingOpening = opening
                return
            }
            await runOffPeak(opening, with: model)
        case .report:
            guard isReady(model) else { return }
            await runScheduledReport(for: model, at: now())
        }
    }

    private func reconcileReadyState() async {
        guard let model, isReady(model), !model.isClosingTemporaryState else { return }
        var consumedPendingOpening = false
        if let opening = pendingOpening {
            pendingOpening = nil
            if isCurrentOpening(opening, for: model, at: now()) {
                consumedPendingOpening = true
                await runOffPeak(opening, with: model)
            }
        }
        if !consumedPendingOpening {
            await model.resumeOffPeakBatchIfNeeded(at: now())
        }
        Task { [weak self] in await self?.recheckDueReport() }
    }

    private func recheckDueReport() async {
        guard let model, isReady(model), !model.isClosingTemporaryState else { return }
        await runScheduledReport(for: model, at: now())
    }

    private func runScheduledReport(for model: WiltedMacModel, at date: Date) async {
        guard model.automationSettings.reportEnabled else { return }
        if let scheduledReportRunner {
            await scheduledReportRunner(date)
        } else {
            await model.morningReport.runScheduledReport(session: nil, now: date)
        }
    }

    private func runOffPeak(_ opening: Date, with model: WiltedMacModel) async {
        guard isCurrentOpening(opening, for: model, at: now()) else { return }
        // Reuse the pre-window result when it still matches this opening, mode
        // and configuration. Otherwise rerun now. Either way the result used
        // is attached to the window record before work starts.
        if let readiness = readiness(for: model) {
            _ = await readiness.ensureForOpening(
                opening: opening, settings: model.automationSettings, now: now(),
                isStillCurrent: { [weak self, weak model] in
                    guard let self, let model else { return false }
                    return self.isCurrentOpening(opening, for: model, at: self.now())
                }
            )
        }
        guard isCurrentOpening(opening, for: model, at: now()) else { return }
        do {
            try await model.runOffPeakOpening(opening, session: nil, now: now)
        } catch {
            // The durable batch remains the source of truth for any later resume.
            logger.error("scheduled Off-peak opening failed")
        }
    }

    private func isCurrentOpening(_ opening: Date, for model: WiltedMacModel, at date: Date) -> Bool {
        guard case let .offPeak(window) = model.automationSettings.processingPolicy else { return false }
        return WiltedOffPeakSchedule.currentOpening(for: window, at: date) == opening
    }

    private func isUpcomingOpening(_ opening: Date, for model: WiltedMacModel, at date: Date) -> Bool {
        guard case let .offPeak(window) = model.automationSettings.processingPolicy else { return false }
        return WiltedOffPeakSchedule.nextOpening(for: window, after: date) == opening
    }

    private func isReady(_ model: WiltedMacModel) -> Bool {
        if case .ready = model.startupState { return model.store != nil }
        return false
    }
}

extension WiltedMacModel {
    @MainActor
    var dailyScheduleController: WiltedMacScheduleController {
        if let existing = dailyScheduleControllerStorage { return existing }
        let controller = WiltedMacScheduleController(model: self)
        dailyScheduleControllerStorage = controller
        return controller
    }

    func startDailyScheduleClock() {
        guard !fixtureMode, !isBackgroundExecution, !isClosingTemporaryState else { return }
        if Self.hostsTests {
            dailyScheduleControllerStorage?.start()
            return
        }
        dailyScheduleController.start()
    }

    func stopDailyScheduleClock() {
        dailyScheduleControllerStorage?.stop()
    }

    func dailyScheduleSettingsChanged() {
        guard !fixtureMode, !isBackgroundExecution else { return }
        dailyScheduleControllerStorage?.settingsChanged()
        guard !Self.hostsTests else { return }
        // The other process reloads preferences as soon as it receives this signal.
        _ = preferences.synchronize()
        WiltedScheduleClock.notifySettingsChanged()
    }

    func dailyScheduleDidBecomeActive() {
        dailyScheduleControllerStorage?.becameActive()
    }

    func dailyScheduleDidBecomeReady() async {
        guard !fixtureMode, !isBackgroundExecution else { return }
        if Self.hostsTests {
            guard let controller = dailyScheduleControllerStorage else { return }
            await controller.libraryDidBecomeReady()
        } else {
            await dailyScheduleController.libraryDidBecomeReady()
        }
    }

    /// Installs a fake one-shot clock for native lifecycle tests.
    func installDailyScheduleControllerForTesting(_ controller: WiltedMacScheduleController) {
        guard Self.hostsTests else { return }
        dailyScheduleControllerStorage = controller
    }
}

// MARK: - Production readiness wiring

extension WiltedWindowReadinessCoordinator {
    /// The live coordinator for the app and the after-Quit helper. Both
    /// processes deliver the scheduled failure alert through the notifier;
    /// only the app's Preparing toggle ever asks for permission. Cloud mode
    /// adds `WiltedCloudTranscriptionChecks` to the shared checks.
    static func production(
        directory: URL, preferences: UserDefaults, assets: WiltedManagedAssets? = nil,
        gcloud: WiltedGcloudRunner? = nil
    ) -> WiltedWindowReadinessCoordinator {
        let assets = assets ?? WiltedManagedAssets()
        let labeller = AdLabellerPreferences(preferences: preferences)
        let configURL = WiltedCloudConfig.url(in: directory)
        // A unit-test host never starts the real gcloud.
        let runner: WiltedGcloudRunner
        if let gcloud {
            runner = gcloud
        } else if WiltedMacModel.hostsTests {
            runner = { _, _ in .notInstalled }
        } else {
            runner = WiltedGcloudProcess.runner()
        }
        // The same checks with or without the window they are for, which the
        // per-window spending check needs.
        let makeChecks: @MainActor (
            WiltedWindowReadiness.Mode, WiltedAutomationSettings, Date?
        ) -> [WiltedWindowReadiness.Check] = { mode, settings, opening in
            let cloud = WiltedCloudTranscriptionChecks(
                configURL: configURL, directory: directory, runner: runner, caps: settings.cloudSpendCaps,
                windowOpening: opening)
            return WiltedWindowReadiness.checks(for: mode, probes: .local(
                settings: settings, directory: directory, assets: assets, preferences: preferences,
                cloud: cloud
            ), cloud: cloud.checks())
        }
        return WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, settings in
                makeChecks(mode, settings, nil)
            },
            makeChecksForOpening: { mode, settings, opening in
                makeChecks(mode, settings, opening)
            },
            mode: { $0.transcriptionModel.isCloud ? .cloud : .local },
            digest: { mode, settings in
                WiltedWindowReadiness.configDigest(
                    mode: mode, settings: settings, labeller: labeller.provider.rawValue,
                    afterQuitEnabled: WiltedBackgroundService.isEnabled(preferences: preferences),
                    cloudImageDigest: mode == .cloud
                        ? WiltedCloudConfig.current(at: configURL)?.imageDigest : nil
                )
            },
            notifier: WiltedReadinessNotifier(directory: directory)
        )
    }
}

extension WiltedWindowReadiness.Probes {
    /// Reuses the probes behind Settings. A unit-test host never reads the live speech service.
    @MainActor
    static func local(
        settings: WiltedAutomationSettings, directory: URL,
        assets: WiltedManagedAssets, preferences: UserDefaults,
        cloud: WiltedCloudTranscriptionChecks? = nil
    ) -> Self {
        var reader = WiltedManagedAssets.defaultDaemonStatusReader
        if WiltedMacModel.hostsTests {
            reader = { _ in throw WiltedManagedAssets.DaemonUnreachableError() }
        }
        let inventory = WiltedReadinessInventory(paths: assets.paths, artifacts: assets.artifacts, reader: reader)
        let afterQuit = WiltedBackgroundService.isEnabled(preferences: preferences)
        let provider = AdLabellerPreferences(preferences: preferences).provider
        let environment = ProcessInfo.processInfo.environment
        let bundleURL = Bundle.main.bundleURL
        let model = settings.transcriptionModel
        let needsSpeech = settings.transcriptPolicy != .noLocalSTT
        let removeAds = settings.removeAds
        let settingsPath = "Settings > Tools & Models"
        return Self(
            helper: {
                guard afterQuit else { return .ready("The after-Quit helper is off.") }
                let library = directory.appendingPathComponent("library.sqlite")
                if WiltedBackgroundReadiness.isCurrent(in: directory, libraryURL: library) { return .ready() }
                return .warning(
                    "The after-Quit helper has not confirmed this installed build.",
                    fix: "Open Wilted once after installing so it can confirm the helper."
                )
            },
            speechService: {
                guard needsSpeech else { return .ready("Local speech-to-text is off.") }
                guard await inventory.snapshot().cohere != .daemonUnreachable else {
                    return .failed("The speech service is not running.",
                                   fix: "Start the Wilted speech service, then check again.")
                }
                return .ready()
            },
            models: {
                guard needsSpeech else { return .ready("Local speech-to-text is off.") }
                let snapshot = await inventory.snapshot()
                switch model {
                case .parakeet:
                    let status = snapshot.rows[WiltedManagedAssets.parakeetID]?.status ?? "Unknown"
                    guard status == "Installed for Wilted" || status == "Available in shared Hugging Face cache"
                    else {
                        return .failed("The Parakeet model is not ready: \(status).",
                                       fix: "Download the Parakeet model in \(settingsPath).")
                    }
                case .cohere2BQ4:
                    guard snapshot.cohere == .installed else {
                        let status = WiltedManagedAssets.cohereInventoryRow(from: snapshot.cohere).status
                        return .failed("The Cohere model is not ready: \(status).",
                                       fix: "Install it with \(WiltedManagedAssets.cohereInstallCommand), then check again.")
                    }
                case .cloud:
                    // Cloud readiness is the Cloud checks, never a local model answer.
                    guard let cloud else {
                        return .failed("Cloud transcription is not set up.", fix: PodcastCloudTranscriptionConfig.setupCommand)
                    }
                    return await cloud.combinedOutcome()
                }
                return .ready()
            },
            worker: {
                let status = await inventory.snapshot().rows["python-worker"]?.status ?? "Unknown"
                guard status == "Ready in a shared installation" || status == "Bundled worker · external Python found"
                else {
                    return .failed("The speech helper is not ready: \(status).",
                                   fix: "Open \(settingsPath) and finish the Speech helper setup.")
                }
                return .ready()
            },
            ffmpeg: {
                guard MediaToolResolver(bundleURL: bundleURL, environment: environment).resolve(tool: "ffmpeg") != nil
                else {
                    return .failed("FFmpeg was not found.",
                                   fix: "Install FFmpeg (brew install ffmpeg) or reinstall Wilted, then check again.")
                }
                return .ready()
            },
            labeller: {
                guard removeAds else { return .ready("Ad removal is off.") }
                guard !provider.requiresSavedKey else { return .ready("\(provider.displayName) uses a saved key.") }
                let fix = "Fix \(provider.displayName) in Settings > Preparing, or choose another labeller."
                switch await LabellerCommandLineCheck.check(provider: provider) {
                case .ready: return .ready()
                case .notFound: return .failed("\(provider.displayName) was not found.", fix: fix)
                case .notSignedIn: return .failed("\(provider.displayName) is not signed in.", fix: fix)
                case .toolsNotDisableable:
                    return .failed(LabellerCommandLineRefusal.toolsNotDisableableSentence, fix: fix)
                case let .failed(reason): return .warning(reason, fix: fix)
                }
            }
        )
    }
}

/// One shared look at the assets and speech service per readiness run, so
/// several checks never probe the same thing twice.
private actor WiltedReadinessInventory {
    struct Snapshot: Sendable {
        let rows: [String: WiltedManagedAssets.Row]
        let cohere: WiltedManagedAssets.CohereInventoryState
    }

    private let paths: WiltedManagedAssetPaths
    private let artifacts: [WiltedManagedAssetArtifact]
    private let reader: WiltedManagedAssets.SpeechDaemonStatusReader
    private var task: Task<Snapshot, Never>?

    init(
        paths: WiltedManagedAssetPaths, artifacts: [WiltedManagedAssetArtifact],
        reader: @escaping WiltedManagedAssets.SpeechDaemonStatusReader
    ) {
        self.paths = paths
        self.artifacts = artifacts
        self.reader = reader
    }

    func snapshot() async -> Snapshot {
        if let task { return await task.value }
        let (paths, artifacts, reader) = (self.paths, self.artifacts, self.reader)
        let task = Task.detached(priority: .utility) { () -> Snapshot in
            let cohere = WiltedManagedAssets.probeCohereInventory(paths: paths, daemonStatusReader: reader)
            let rows = WiltedManagedAssets.makeInventory(paths: paths, artifacts: artifacts, cohereState: cohere)
            return Snapshot(
                rows: Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                cohere: cohere
            )
        }
        self.task = task
        return await task.value
    }
}

#endif
