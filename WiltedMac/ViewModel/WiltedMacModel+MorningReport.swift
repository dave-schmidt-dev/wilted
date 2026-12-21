import Foundation
import Observation
import ObjectiveC
import OSLog

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
import WiltedWeather

/// When a report is due. A missed run is made up within two hours of its scheduled time.
enum MorningReportSchedule {
    static let missedRunWindow: TimeInterval = 2 * 3600

    /// Today's scheduled moment for `time`, in the calendar's time zone.
    static func scheduledDate(on day: Date, at time: WiltedAutomationLocalTime, calendar: Calendar) -> Date? {
        calendar.date(bySettingHour: time.hour, minute: time.minute, second: 0, of: day)
    }

    /// The day key stored once a run for that day has started.
    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Due when today's time has passed, no more than two hours ago, and today has not run yet.
    static func isDue(now: Date, time: WiltedAutomationLocalTime, lastRunDay: String?, calendar: Calendar) -> Bool {
        guard let scheduled = scheduledDate(on: now, at: time, calendar: calendar) else { return false }
        let elapsed = now.timeIntervalSince(scheduled)
        return elapsed >= 0 && elapsed <= missedRunWindow && lastRunDay != dayKey(now, calendar: calendar)
    }

    /// A scheduled day is still inside its two-hour missed-run window.
    static func isWithinRunWindow(
        now: Date, scheduledDay: String, time: WiltedAutomationLocalTime, calendar: Calendar
    ) -> Bool {
        guard dayKey(now, calendar: calendar) == scheduledDay,
              let scheduled = scheduledDate(on: now, at: time, calendar: calendar) else { return false }
        let elapsed = now.timeIntervalSince(scheduled)
        return elapsed >= 0 && elapsed <= missedRunWindow
    }
}

/// What the Mac activity area and Settings show about the report.
enum WiltedMorningReportState: Equatable, Sendable {
    case idle
    case building(fraction: Double, detail: String)
    case published(title: String, at: Date)
    /// No report was published; `reason` is shown in Settings and the previous report stays.
    case notPublished(reason: String)

    var isBuilding: Bool {
        if case .building = self { return true }
        return false
    }

    /// The one Settings line under the daily report; nil before any run this launch.
    func caption(timeStyle: (Date) -> String = { $0.formatted(date: .abbreviated, time: .shortened) }) -> String? {
        switch self {
        case .idle: nil
        case let .building(fraction, detail): "Building… \(Int((fraction * 100).rounded()))% \(detail)"
        case let .published(_, at): "Last report: \(timeStyle(at))"
        case let .notPublished(reason): reason
        }
    }

    /// Build now needs the daily report on and no run in progress.
    static func buildNowDisabled(state: WiltedMorningReportState, reportEnabled: Bool) -> Bool {
        state.isBuilding || !reportEnabled
    }

    /// The Build now button's help text: why it is disabled, or what it does.
    static func buildNowHelp(state: WiltedMorningReportState, reportEnabled: Bool) -> String {
        if !reportEnabled { return "Turn on Daily report first" }
        if state.isBuilding { return "A report is being built" }
        return "Build today's report now"
    }
}

/// Builds the scheduled report and owns its visible state. The shared daily
/// schedule clock delivers automatic report events.
@MainActor
@Observable
final class WiltedMorningReportController {
    typealias SyntheticBuilder = @MainActor (_ now: Date, _ coordinates: WiltedCoordinates?) async throws -> MorningReportOutcome

    static let lastRunPreferenceKey = "wilted.morningReport.lastRunDay"
    static let defaultRetryDelay: TimeInterval = 5 * 60
    private(set) var state: WiltedMorningReportState = .idle
    @ObservationIgnored private weak var model: WiltedMacModel?
    @ObservationIgnored private var running = false
    @ObservationIgnored var syntheticBuilder: SyntheticBuilder?
    /// The one scheduled retry waits this long; tests may shorten it or replace the sleep.
    @ObservationIgnored var retryDelay: TimeInterval = WiltedMorningReportController.defaultRetryDelay
    @ObservationIgnored var retrySleep: @MainActor (TimeInterval) async throws -> Void = {
        try await Task.sleep(for: .seconds($0))
    }
    @ObservationIgnored private let locationOverride: WiltedLocationProvider?
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let logger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "MorningReport")
    @ObservationIgnored private let narrationLogger = Logger(subsystem: "com.zerodelta.wilted.mac", category: "Narration")

    init(model: WiltedMacModel, location: WiltedLocationProvider? = nil,
         now: @escaping @MainActor () -> Date = { Date() }) {
        self.model = model
        locationOverride = location
        self.now = now
    }

    func start() {
        model?.startDailyScheduleClock()
    }

    func stop() { model?.stopDailyScheduleClock() }

    /// Applies the same durable daily claim in the GUI and helper processes.
    func runScheduledReport(session: WiltedBackgroundSession?, now scheduledNow: Date) async {
        guard let model, !model.isClosingTemporaryState, !running,
              model.automationSettings.reportEnabled else { return }
        guard model.store != nil else {
            state = .notPublished(reason: "No report built: the library is not open.")
            return
        }
        let directory = model.libraryURL.deletingLastPathComponent()
        let claims = WiltedBackgroundReportClaims(directory: directory)
        let lastRunDay: String?
        do {
            try refreshClaimOnTakeover()
            lastRunDay = Self.laterDay(
                model.preferences.string(forKey: Self.lastRunPreferenceKey), try claims.claimedDay())
        } catch {
            state = .notPublished(reason: "No report built: the daily schedule could not be read.")
            logger.error("daily report schedule could not be read")
            return
        }
        let calendar = Calendar.current
        guard MorningReportSchedule.isDue(
            now: scheduledNow, time: model.automationSettings.reportTime,
            lastRunDay: lastRunDay, calendar: calendar) else { return }

        let start = WiltedBackgroundHistory.Event(
            kind: .report, title: "Morning report", startedAt: scheduledNow,
            outcome: .running, afterQuit: session != nil)
        if let session {
            guard session.isEnabled() else {
                do {
                    try session.history.record(Self.terminal(
                        start, at: now(), outcome: .skipped, reason: .serviceUnavailable))
                    state = .notPublished(reason: "No report built: after-quit reporting is unavailable.")
                } catch {
                    state = .notPublished(reason: "No report built: the daily result could not be recorded.")
                    logger.error("disabled background report result could not be recorded")
                }
                return
            }
            do {
                try session.begin(start)
            } catch {
                try? session.finish(Self.terminal(
                    start, at: now(), outcome: .skipped, reason: .serviceUnavailable))
                state = .notPublished(reason: "No report built: background work is unavailable.")
                return
            }
        } else {
            do {
                try WiltedBackgroundHistory(directory: directory).record(start)
            } catch {
                state = .notPublished(reason: "No report built: the daily result could not be recorded.")
                logger.error("foreground daily report start could not be recorded")
                return
            }
        }

        let day = MorningReportSchedule.dayKey(scheduledNow, calendar: calendar)
        let claimed: Bool
        do {
            claimed = try claims.claim(dayKey: day, claimedAt: scheduledNow,
                                       legacyDay: model.preferences.string(forKey: Self.lastRunPreferenceKey))
        } catch {
            try? finish(start, outcome: .failed, reason: .storage, session: session)
            state = .notPublished(reason: "No report built: the daily schedule could not be saved.")
            logger.error("daily report claim could not be saved")
            return
        }
        guard claimed else {
            do {
                try finish(start, outcome: .skipped, reason: .previousRun, session: session)
            } catch {
                state = .notPublished(reason: "No report built: the daily result could not be recorded.")
                logger.error("duplicate daily report result could not be recorded")
            }
            return
        }
        model.preferences.set(day, forKey: Self.lastRunPreferenceKey)
        await performBuild(start: start, scheduledDay: day, session: session)
    }

    /// Build now remains immediate and independent of automatic consent or due time.
    func buildNow(now: Date = Date()) async {
        guard let model, !model.isClosingTemporaryState, !running else { return }
        guard model.store != nil else {
            state = .notPublished(reason: "No report built: the library is not open.")
            return
        }
        running = true
        defer { running = false }
        let calendar = Calendar.current
        let day = MorningReportSchedule.dayKey(now, calendar: calendar)
        do {
            try WiltedBackgroundReportClaims(directory: model.libraryURL.deletingLastPathComponent())
                .forceClaim(dayKey: day, claimedAt: now)
            model.preferences.set(day, forKey: Self.lastRunPreferenceKey)
        } catch {
            state = .notPublished(reason: "No report built: the daily schedule could not be saved.")
            logger.error("manual report claim could not be saved")
            return
        }
        state = .building(fraction: 0, detail: "Starting the morning report")
        let coordinates = await reportLocation(for: model).reportCoordinates()
        let outcome = await buildOutcome(now: now, coordinates: coordinates, session: nil, id: nil)
        await apply(outcome, at: now, model: model, reload: true)
    }

    private func performBuild(start: WiltedBackgroundHistory.Event, scheduledDay: String,
                              session: WiltedBackgroundSession?) async {
        guard let model, model.store != nil else {
            try? finish(start, outcome: .skipped, reason: .unavailable, session: session)
            state = .notPublished(reason: "No report built: the library is not open.")
            return
        }
        running = true
        var ownsRunning = true
        defer { if ownsRunning { running = false } }
        guard let outcome = await scheduledBuildOutcome(
            start: start, scheduledDay: scheduledDay, session: session) else { return }
        await finishAndApply(outcome, start: start, model: model, session: session)
        guard Self.isTransientFailure(outcome) else { return }

        let delay = max(0, retryDelay)
        guard canRetry(at: now().addingTimeInterval(delay), scheduledDay: scheduledDay,
                       model: model, session: session) else { return }
        // A manual Build now stays immediate while the scheduled retry waits.
        running = false
        ownsRunning = false
        do {
            try await retrySleep(delay)
        } catch {
            return
        }
        guard !running else { return }
        if case .published = state { return }
        running = true
        ownsRunning = true
        guard canRetry(at: now(), scheduledDay: scheduledDay, model: model, session: session),
              session?.stopRequested(for: start.id) != true else { return }
        if let session {
            do {
                try session.begin(start)
            } catch {
                return
            }
        }
        narrationLogger.notice("scheduled morning report failed; retrying once")
        guard let retried = await scheduledBuildOutcome(
            start: start, scheduledDay: scheduledDay, session: session) else { return }
        await finishAndApply(retried, start: start, model: model, session: session)
    }

    /// Runs one scheduled attempt's checks and build; nil means it already handled an exit.
    private func scheduledBuildOutcome(start: WiltedBackgroundHistory.Event, scheduledDay: String,
                                       session: WiltedBackgroundSession?) async -> MorningReportOutcome? {
        guard let model, model.store != nil else {
            try? finish(start, outcome: .skipped, reason: .unavailable, session: session)
            state = .notPublished(reason: "No report built: the library is not open.")
            return nil
        }
        state = .building(fraction: 0, detail: "Waiting for an authorized location fix")
        session?.progress("Building report", for: start.id)
        if stopIfRequested(start, session: session) { return nil }
        let coordinates = await reportLocation(for: model).reportCoordinates()

        let checkedAt = now()
        guard MorningReportSchedule.isWithinRunWindow(
            now: checkedAt, scheduledDay: scheduledDay,
            time: model.automationSettings.reportTime, calendar: .current) else {
            try? finish(start, outcome: .skipped, reason: .expired, session: session)
            state = .notPublished(reason: "No report built: the two-hour report window has passed.")
            return nil
        }
        guard model.automationSettings.reportEnabled else {
            try? finish(start, outcome: .skipped, reason: .disabled, session: session)
            state = .notPublished(reason: "No report built: the daily report is turned off.")
            return nil
        }
        if let session {
            guard session.isEnabled() else {
                try? finish(start, outcome: .skipped, reason: .serviceUnavailable, session: session)
                state = .notPublished(reason: "No report built: after-quit reporting is unavailable.")
                return nil
            }
            if stopIfRequested(start, session: session) { return nil }
        }
        guard model.store != nil else {
            try? finish(start, outcome: .skipped, reason: .unavailable, session: session)
            state = .notPublished(reason: "No report built: the library is not open.")
            return nil
        }
        return await buildOutcome(now: start.startedAt, coordinates: coordinates,
                                  session: session, id: start.id)
    }

    private func finishAndApply(_ outcome: MorningReportOutcome, start: WiltedBackgroundHistory.Event,
                                model: WiltedMacModel, session: WiltedBackgroundSession?) async {
        var (terminalOutcome, reason) = Self.historyResult(for: outcome)
        if reason == .cancelled, let session, !session.isEnabled() {
            terminalOutcome = .skipped
            reason = .serviceUnavailable
        }
        try? finish(start, outcome: terminalOutcome, reason: reason, session: session)
        await apply(outcome, at: start.startedAt, model: model, reload: session == nil)
    }

    private func canRetry(at date: Date, scheduledDay: String, model: WiltedMacModel,
                          session: WiltedBackgroundSession?) -> Bool {
        guard !model.isClosingTemporaryState, model.store != nil,
              model.automationSettings.reportEnabled,
              MorningReportSchedule.isWithinRunWindow(
                now: date, scheduledDay: scheduledDay,
                time: model.automationSettings.reportTime, calendar: .current) else { return false }
        if let session, !session.isEnabled() { return false }
        return true
    }

    private func buildOutcome(now: Date, coordinates: WiltedCoordinates?,
                              session: WiltedBackgroundSession?, id: UUID?) async -> MorningReportOutcome {
        guard let model, let store = model.store else {
            return .skipped(reason: "No report built: the library is not open.")
        }
        if let syntheticBuilder {
            return await buildWithStopMonitoring(session: session, id: id) {
                do {
                    return try await syntheticBuilder(now, coordinates)
                } catch {
                    return Self.outcome(for: error)
                }
            }
        }
        let builder = makeBuilder(store: store, model: model, coordinates: coordinates)
        return await buildWithStopMonitoring(session: session, id: id) { [weak self] in
            await builder.build(now: now) { [weak self] step in
                Task { @MainActor in
                    if case .building = self?.state {
                        self?.state = .building(fraction: step.fraction, detail: step.detail)
                    }
                }
            }
        }
    }

    /// Builds a `MorningReportBuilder` wired to this model's playback media lease, so retired
    /// earlier reports are leased before saving and reclaimed only while the lease is held.
    func makeBuilder(
        store: LocalLibraryStore,
        model: WiltedMacModel,
        coordinates: WiltedCoordinates?,
        renderVoice: MorningReportBuilder.VoiceRenderer? = nil,
        forecast: MorningReportBuilder.Forecast? = nil,
        headlines: MorningReportBuilder.HeadlineSource? = nil,
        calendar: Calendar = .current
    ) -> MorningReportBuilder {
        let settings = model.automationSettings
        let contact = settings.nwsContact
        let resolvedRenderVoice = renderVoice ?? { text, voiceID, outputURL in
            try await ArticleNarrationCoordinator().synthesizeShortText(text, voiceID: voiceID, outputURL: outputURL)
        }
        let resolvedForecast = forecast ?? { latitude, longitude in
            let client = NWSClient(
                appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
                repositoryURL: "https://github.com/dave-schmidt-dev/wilted", contact: contact)
            return Self.todaysPeriods(try await client.forecast(lat: latitude, lon: longitude))
        }
        return MorningReportBuilder(
            store: store,
            voiceID: model.morningReportVoiceID,
            renderVoice: resolvedRenderVoice,
            coordinates: { coordinates.map { ($0.latitude, $0.longitude) } },
            forecast: resolvedForecast,
            headlines: headlines,
            feedClient: model.podcastFeedClient,
            topics: HeadlineTopicFilter(skipSports: settings.skipSportsHeadlines, words: settings.skippedHeadlineWords),
            calendar: calendar,
            leaseMedia: Self.mediaLeaseAcquirer(for: model))
    }

    static func mediaLeaseAcquirer(for model: WiltedMacModel) -> MorningReportBuilder.MediaLeaseAcquirer {
        { [weak model] candidates in
            await MainActor.run {
                guard let model else {
                    return MorningReportBuilder.MediaLeaseGrant(leased: [], release: {})
                }
                guard let player = model.playback else {
                    return MorningReportBuilder.MediaLeaseGrant(leased: candidates, release: {})
                }
                guard let lease = player.leaseMediaForDeletion(candidates) else {
                    return MorningReportBuilder.MediaLeaseGrant(leased: [], release: {})
                }
                return MorningReportBuilder.MediaLeaseGrant(leased: candidates) {
                    await MainActor.run { player.release(lease) }
                }
            }
        }
    }

    private func buildWithStopMonitoring(
        session: WiltedBackgroundSession?, id: UUID?,
        build: @escaping @MainActor () async -> MorningReportOutcome
    ) async -> MorningReportOutcome {
        let task = Task { await build() }
        guard let session, let id else { return await task.value }
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                if session.stopRequested(for: id) { task.cancel(); return }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        let result = await task.value
        monitor.cancel()
        return result
    }

    private func apply(_ outcome: MorningReportOutcome, at date: Date,
                       model: WiltedMacModel, reload: Bool) async {
        switch outcome {
        case let .published(_, title, seconds, headlines, _):
            logger.info("report published: \(Int(seconds)) s, \(headlines) headlines")
            state = .published(title: title, at: date)
            if reload {
                await model.reloadLibraryRows()
                await model.refreshPodcastQueueState()
            }
        case let .skipped(reason):
            logger.notice("report was not published")
            state = .notPublished(reason: Self.safeBuilderReason(reason))
        }
    }

    private func finish(_ start: WiltedBackgroundHistory.Event,
                        outcome: WiltedBackgroundHistory.Outcome,
                        reason: WiltedBackgroundHistory.Reason?,
                        session: WiltedBackgroundSession?) throws {
        let event = Self.terminal(start, at: now(), outcome: outcome, reason: reason)
        if let session {
            try session.finish(event)
        } else if let model {
            try WiltedBackgroundHistory(directory: model.libraryURL.deletingLastPathComponent()).record(event)
        }
    }

    private func stopIfRequested(_ event: WiltedBackgroundHistory.Event,
                                 session: WiltedBackgroundSession?) -> Bool {
        guard let session, session.stopRequested(for: event.id) else { return false }
        let enabled = session.isEnabled()
        try? finish(event, outcome: enabled ? .stopped : .skipped,
                    reason: enabled ? .stoppedByUser : .serviceUnavailable, session: session)
        state = .notPublished(reason: enabled
            ? "No report built: the background run was stopped."
            : "No report built: after-quit reporting is unavailable.")
        return true
    }

    private func refreshClaimOnTakeover() throws {
        guard let model,
              let day = try WiltedBackgroundReportClaims(
                directory: model.libraryURL.deletingLastPathComponent()).claimedDay() else { return }
        let legacy = model.preferences.string(forKey: Self.lastRunPreferenceKey)
        if legacy == nil || legacy! < day {
            model.preferences.set(day, forKey: Self.lastRunPreferenceKey)
        }
    }

    private static func laterDay(_ left: String?, _ right: String?) -> String? {
        switch (left, right) {
        case let (left?, right?): max(left, right)
        case let (left?, nil): left
        case let (nil, right?): right
        case (nil, nil): nil
        }
    }

    private static func terminal(_ event: WiltedBackgroundHistory.Event, at date: Date,
                                 outcome: WiltedBackgroundHistory.Outcome,
                                 reason: WiltedBackgroundHistory.Reason? = nil) -> WiltedBackgroundHistory.Event {
        WiltedBackgroundHistory.Event(
            id: event.id, kind: .report, title: event.title, startedAt: event.startedAt,
            finishedAt: date, outcome: outcome, reason: reason, afterQuit: event.afterQuit)
    }

    private static let transientFailureReasons: Set<String> = [
        "No report published: this Mac is offline.",
        "No report published: the connection timed out.",
        "No report published: the speech engine is not available.",
        "No report published: something went wrong while building it. Try Build now.",
        "No report built: the speech engine returned invalid audio.",
        "No report built: the forecast could not be fetched, and no headline feeds are set up.",
    ]

    /// A scheduled failure a later attempt may clear: speech synthesis, network or an unexpected error.
    private static func isTransientFailure(_ outcome: MorningReportOutcome) -> Bool {
        guard case let .skipped(reason) = outcome else { return false }
        return transientFailureReasons.contains(reason)
    }

    private static func outcome(for error: Error) -> MorningReportOutcome {
        if error is CancellationError { return .skipped(reason: "The report was cancelled.") }
        if let narration = error as? ArticleNarrationError, narration == .cancelled {
            return .skipped(reason: "The report was cancelled.")
        }
        let reason = switch ReportFailureCause.of(error) {
        case .offline: "No report published: this Mac is offline."
        case .timedOut: "No report published: the connection timed out."
        case .speechUnavailable: "No report published: the speech engine is not available."
        case .other: "No report published: something went wrong while building it. Try Build now."
        }
        return .skipped(reason: reason)
    }

    private static func historyResult(
        for outcome: MorningReportOutcome
    ) -> (WiltedBackgroundHistory.Outcome, WiltedBackgroundHistory.Reason?) {
        switch outcome {
        case .published:
            (.completed, nil)
        case let .skipped(message) where message.localizedCaseInsensitiveContains("cancel"):
            (.stopped, .cancelled)
        case let .skipped(message) where message.localizedCaseInsensitiveContains("already built"):
            (.skipped, .previousRun)
        case let .skipped(message) where message.contains("no location is set")
            || message.contains("forecast") && message.contains("headline feeds are not set up"):
            (.skipped, .noReport)
        case .skipped:
            (.failed, .processingFailed)
        }
    }

    private static func safeBuilderReason(_ reason: String) -> String {
        switch reason {
        case "No report built: no location is set, and no headline feeds are set up.",
             "No report built: the forecast could not be fetched, and no headline feeds are set up.",
             "No report built: the forecast is not available, and no headline feeds are set up.",
             "No report built: no forecast, and no headline feeds are set up.",
             "No report built: the report text exceeds the local voice limit.",
             "No report built: the speech engine returned invalid audio.",
             "No report published: this Mac is offline.",
             "No report published: the connection timed out.",
             "No report published: the speech engine is not available.",
             "No report published: something went wrong while building it. Try Build now.",
             "The report was cancelled.",
             "Today's report was already built; it stays.":
            return reason
        default:
            if reason.hasPrefix("No report published: the audio ran "), reason.contains("over the 300 s limit.") {
                return "No report published: the generated audio exceeded the five-minute limit. The previous report stays."
            }
            return "No report was published; the previous report was kept."
        }
    }

    private func reportLocation(for model: WiltedMacModel) -> WiltedLocationProvider {
        let provider = locationOverride ?? model.bulletinHub.location
        // A cold helper does not start the bulletin producer, which normally
        // supplies the saved fallback when the foreground library opens.
        provider.typedCoordinates = model.automationSettings.typedCoordinates
        return provider
    }

    /// Today's periods: through the first night period (all of them when there is none).
    nonisolated static func todaysPeriods(_ periods: [NWSForecastPeriod]) -> [MorningReportForecastPeriod] {
        let end = periods.firstIndex { !$0.isDaytime }.map { $0 + 1 } ?? periods.count
        return periods.prefix(end).map {
            MorningReportForecastPeriod(name: $0.name, text: MorningReportForecastText.spokenForecast($0))
        }
    }
}

nonisolated(unsafe) private var morningReportControllerKey: UInt8 = 0

extension WiltedMacModel {
    var morningReport: WiltedMorningReportController {
        if let existing = objc_getAssociatedObject(self, &morningReportControllerKey) as? WiltedMorningReportController {
            return existing
        }
        let controller = WiltedMorningReportController(model: self)
        objc_setAssociatedObject(self, &morningReportControllerKey, controller, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return controller
    }

    /// Compatibility entry point; the model owns one shared daily clock.
    func startMorningReportSchedule() { morningReport.start() }

    /// Runs only the due automatic report in the after-quit helper.
    func runBackgroundReportIfDue(session: WiltedBackgroundSession, now: Date) async {
        await morningReport.runScheduledReport(session: session, now: now)
    }
}
#endif
