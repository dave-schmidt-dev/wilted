import SwiftUI

/// The reader-facing shape of one readiness result: the headline counts the
/// problems, each check keeps its own words, and only a problem carries its
/// reason and fix. Pure, so the counts and the quiet ready rows are testable.
enum WiltedWindowReadinessPresentation {
    struct Row: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let status: WiltedWindowReadiness.Status
        let reason: String?
        let fix: String?

        var isProblem: Bool { status != .ready }

        var statusLabel: String {
            switch status {
            case .ready: "Ready"
            case .warning: "Warning"
            case .failed: "Failed"
            }
        }

        var tone: WiltedStatusTone {
            switch status {
            case .ready: .positive
            case .warning: .caution
            case .failed: .failure
            }
        }

        /// One sentence for VoiceOver, without the visual line breaks.
        var spokenLine: String {
            var parts = [title, statusLabel]
            if let reason { parts.append(reason) }
            if let fix { parts.append(fix) }
            return parts.joined(separator: ", ")
        }
    }

    static func rows(for result: WiltedWindowReadiness.Result) -> [Row] {
        result.checks.map { check in
            Row(
                id: check.id,
                title: check.title,
                status: check.status,
                reason: check.status == .ready ? nil : check.reason,
                fix: check.status == .ready ? nil : check.fix
            )
        }
    }

    /// "Next window: ready", or the count of checks that are not.
    static func headline(for result: WiltedWindowReadiness.Result) -> String {
        let problems = result.checks.filter { $0.status != .ready }.count
        return "Next window: "
            + (problems == 0 ? "ready" : "\(problems) problem\(problems == 1 ? "" : "s")")
    }

    static func tone(for result: WiltedWindowReadiness.Result) -> WiltedStatusTone {
        switch result.status {
        case .ready: .positive
        case .warning: .caution
        case .failed: .failure
        }
    }

    static func lastCheckedLabel(at date: Date) -> String {
        "Last checked " + date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Loads the stored result for the next opening, runs Check now through the
/// shared coordinator, and carries the alert opt-in for the toggle. It never
/// shows a result for an opening or configuration that changed under it.
@MainActor
@Observable
final class WiltedWindowReadinessController {
    private let coordinator: WiltedWindowReadinessCoordinator?
    private let notifier: WiltedReadinessNotifier?
    private let settings: @MainActor () -> WiltedAutomationSettings
    private let now: @MainActor () -> Date

    private(set) var opening: Date?
    private(set) var result: WiltedWindowReadiness.Result?
    private var refreshGeneration = 0

    init(
        coordinator: WiltedWindowReadinessCoordinator?,
        settings: @escaping @MainActor () -> WiltedAutomationSettings,
        now: @escaping @MainActor () -> Date = { Date() },
        notifier: WiltedReadinessNotifier?
    ) {
        self.coordinator = coordinator
        self.settings = settings
        self.now = now
        self.notifier = notifier
    }

    /// The Preparing page's live coordinator, or nil where no probe may run.
    convenience init(model: WiltedMacModel) {
        let coordinator = model.dailyScheduleController.preparingReadiness
        self.init(
            coordinator: coordinator,
            settings: { [weak model] in model?.automationSettings ?? .defaults },
            notifier: coordinator?.notifier
        )
    }

    /// The shared live progress of any running check, scheduled or manual.
    var progress: WiltedWindowReadinessProgress? { coordinator?.progress }
    var alerts: WiltedReadinessNotifier? { notifier }
    var isUnavailable: Bool { coordinator == nil }

    /// Reloads the stored result for the next opening under the current
    /// settings. A changed configuration never shows its old result.
    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        await notifier?.reload()
        guard generation == refreshGeneration else { return }
        let current = settings()
        guard case let .offPeak(window) = current.processingPolicy else {
            opening = nil
            result = nil
            return
        }
        opening = WiltedOffPeakSchedule.nextOpening(for: window, after: now())
        guard let coordinator, let opening else {
            result = nil
            return
        }
        result = nil
        let stored = await coordinator.storedResult(opening: opening, settings: current)
        guard generation == refreshGeneration else { return }
        let latest = settings()
        guard nextOpening(for: latest) == opening,
              coordinator.binding(opening: opening, settings: latest)
                .matches(coordinator.binding(opening: opening, settings: current)) else {
            if latest != current {
                await refresh()
            } else {
                self.opening = nextOpening(for: latest)
            }
            return
        }
        result = stored
    }

    /// Check now: a fresh run for the next opening, shared progress, and no
    /// alert — the scheduled check for that opening still decides one.
    func checkNow() async {
        guard let coordinator, let opening else { return }
        let generation = refreshGeneration
        let checkedSettings = settings()
        guard let fresh = await coordinator.refreshNow(opening: opening, settings: checkedSettings) else {
            return
        }
        guard generation == refreshGeneration else { return }
        let latest = settings()
        guard nextOpening(for: latest) == opening,
              fresh.binding.matches(coordinator.binding(opening: opening, settings: latest)) else {
            result = nil
            await refresh()
            return
        }
        result = fresh
    }

    private func nextOpening(for settings: WiltedAutomationSettings) -> Date? {
        guard case let .offPeak(window) = settings.processingPolicy else { return nil }
        return WiltedOffPeakSchedule.nextOpening(for: window, after: now())
    }

    /// The toggle's action; the notifier owns the opt-in and its persistence.
    func setAlertsEnabled(_ enabled: Bool) async {
        await notifier?.setAlertsEnabled(enabled)
    }
}

/// The Next window card in Settings → Listening → Preparing: the readiness of
/// the next Off-peak opening, its check list, the time of the last check, a
/// Check now button with live progress, and the failure-alert opt-in.
@MainActor
struct WiltedWindowReadinessView: View {
    @State private var controller: WiltedWindowReadinessController
    private let model: WiltedMacModel?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    init(model: WiltedMacModel) {
        self.init(controller: WiltedWindowReadinessController(model: model), model: model)
    }

    /// Test and preview seam: drive a prepared controller directly.
    init(controller: WiltedWindowReadinessController, model: WiltedMacModel? = nil) {
        _controller = State(initialValue: controller)
        self.model = model
    }

    private var isChecking: Bool { controller.progress?.isRunning ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            if controller.isUnavailable {
                Text("Readiness checks are unavailable here.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-readiness-unavailable")
            } else {
                content
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-readiness")
        .task(id: self.controller.opening) {
            await self.controller.refresh()
            guard !Task.isCancelled, let opening = self.controller.opening else { return }
            let secondsUntilOpening = opening.timeIntervalSinceNow
            if secondsUntilOpening > 0 {
                try? await Task.sleep(for: .seconds(secondsUntilOpening))
            }
            guard !Task.isCancelled else { return }
            await self.controller.refresh()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await self.controller.refresh() } }
        }
        .onChange(of: model?.automationSettings) { _, _ in
            Task { await self.controller.refresh() }
        }
        .onChange(of: isChecking) { _, running in
            if !running { Task { await self.controller.refresh() } }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            header
            if isChecking {
                progressLine
            }
            resultList
            if controller.alerts != nil {
                alertsControls
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.small) {
            let headline = controller.result
                .map { WiltedWindowReadinessPresentation.headline(for: $0) } ?? "Next window"
            let tone = controller.result
                .map { WiltedWindowReadinessPresentation.tone(for: $0) } ?? WiltedStatusTone.neutral
            Text(headline)
                .wiltedFont(.utility)
                .fontWeight(.semibold)
                .foregroundStyle(tone.color(colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-readiness-headline")
            Spacer(minLength: WiltedTheme.Spacing.small)
            Button("Check now") {
                Task { await self.controller.checkNow() }
            }
            .buttonStyle(.link)
            .disabled(isChecking || controller.opening == nil)
            .help("Run the readiness checks for the next Off-peak window now.")
            .accessibilityHint("Runs the readiness checks for the next Off-peak window now.")
            .accessibilityIdentifier("wilted-readiness-check-now")
        }
    }

    private var progressLine: some View {
        HStack(spacing: WiltedTheme.Spacing.xSmall) {
            WiltedLoadingMotif(size: .compact)
            Text(controller.progress?.statusText ?? "Checking readiness…")
                .wiltedFont(.utility)
        }
        .accessibilityIdentifier("wilted-readiness-progress")
    }

    @ViewBuilder private var resultList: some View {
        if let result = controller.result {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                ForEach(WiltedWindowReadinessPresentation.rows(for: result)) { row in
                    WiltedWindowReadinessCheckRowView(row: row)
                }
            }
            .accessibilityIdentifier("wilted-readiness-checks")
            Text(WiltedWindowReadinessPresentation.lastCheckedLabel(at: result.finishedAt))
                .wiltedFont(.caption)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .accessibilityIdentifier("wilted-readiness-last-checked")
        } else if controller.opening != nil {
            Text("Not checked yet. Wilted checks 30 minutes before Start.")
                .wiltedFont(.caption)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-readiness-not-checked")
        } else {
            Text("The next opening could not be scheduled.")
                .wiltedFont(.caption)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-readiness-no-opening")
        }
    }

    private var alertsControls: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            Toggle("Alert when the check fails", isOn: Binding(
                get: { self.controller.alerts?.isEnabled ?? false },
                set: { isOn in Task { await self.controller.setAlertsEnabled(isOn) } }
            ))
            .disabled(controller.alerts?.isUpdating ?? false)
            .accessibilityIdentifier("wilted-readiness-alerts")
            .help("Controls notifications for scheduled readiness failures.")
            if controller.alerts?.isUpdating == true {
                Text("Saving alert choice…")
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-readiness-alerts-saving")
            }
            Text("Checks run 30 minutes before Start. One notification covers each failure streak; recovery resets it.")
                .wiltedFont(.caption)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-readiness-alerts-explanation")
            if controller.alerts?.isDenied == true {
                Text("Notifications are off in System Settings. Wilted will keep checking.")
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedStatusTone.caution.color(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-readiness-alerts-denied")
            }
        }
    }
}

/// One check: its name and status, and the plain reason and fix when it is a
/// problem. A ready check stays quiet beyond its one line.
private struct WiltedWindowReadinessCheckRowView: View {
    let row: WiltedWindowReadinessPresentation.Row
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.xSmall) {
                Text(row.title)
                    .wiltedFont(.utility)
                    .lineLimit(1)
                Spacer(minLength: WiltedTheme.Spacing.small)
                Text(row.statusLabel)
                    .wiltedFont(.caption)
                    .foregroundStyle(row.tone.color(colorScheme))
            }
            if let reason = row.reason {
                Text(reason)
                    .wiltedFont(.caption)
                    .foregroundStyle(row.tone.color(colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                if let fix = row.fix {
                    Text("Fix: \(fix)")
                        .wiltedFont(.caption)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.spokenLine)
        .accessibilityIdentifier("wilted-readiness-check-\(row.id)")
    }
}
