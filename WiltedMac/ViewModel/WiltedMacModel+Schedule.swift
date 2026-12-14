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
    private let logger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Schedule")

    private lazy var clock: any WiltedMacScheduleClockDriving = clockFactory(
        { [weak self] in self?.model?.automationSettings ?? .defaults },
        { [weak self] event in await self?.deliver(event) }
    )

    init(model: WiltedMacModel, now: @escaping Now = { Date() },
         scheduledReportRunner: ScheduledReportRunner? = nil,
         clockFactory: @escaping ClockFactory = { settings, fire in
             WiltedScheduleClock(settings: settings, fire: fire)
         }) {
        self.model = model
        self.now = now
        self.scheduledReportRunner = scheduledReportRunner
        self.clockFactory = clockFactory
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
#endif
