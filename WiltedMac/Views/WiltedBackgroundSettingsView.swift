import SwiftUI

/// After-Quit access and its durable activity history inside Listening → Processing.
@MainActor
struct WiltedBackgroundSettingsView: View {
    let model: WiltedMacModel
    @State private var controller: WiltedBackgroundSettingsController
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    init(
        model: WiltedMacModel,
        service: (any WiltedBackgroundServiceClient)? = nil,
        history: WiltedBackgroundHistory? = nil
    ) {
        self.model = model
        let selectedService: any WiltedBackgroundServiceClient
        if let service {
            selectedService = service
        } else if model.fixtureMode || WiltedMacModel.hostsTests {
            selectedService = WiltedIsolatedBackgroundServiceClient()
        } else {
            selectedService = WiltedSystemBackgroundServiceClient(libraryURL: model.libraryURL)
        }
        _controller = State(initialValue: WiltedBackgroundSettingsController(
            preferences: model.preferences,
            service: selectedService,
            history: history ?? WiltedBackgroundHistory(directory: model.libraryURL.deletingLastPathComponent())
        ))
    }

    init(model: WiltedMacModel, controller: WiltedBackgroundSettingsController) {
        self.model = model
        _controller = State(initialValue: controller)
    }

    var body: some View {
        @Bindable var controller = controller
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            Divider()
            Toggle("Run after quitting Wilted", isOn: Binding(
                get: { controller.optedIn },
                set: { enabled in Task { await controller.setEnabled(enabled) } }
            ))
            .disabled(controller.isChanging)
            .accessibilityHint("Lets Wilted check saved automatic work times after you quit.")
            .accessibilityIdentifier("wilted-background-after-quit")

            Text(controller.statusMessage)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-background-status")

            if controller.isChanging {
                HStack(spacing: WiltedTheme.Spacing.xSmall) {
                    ProgressView().controlSize(.small)
                    Text("Updating Login Item…").wiltedFont(.utility)
                }
                .accessibilityIdentifier("wilted-background-progress")
            }

            if let message = controller.changeMessage {
                Text(message)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.error, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("wilted-background-change-error")
            }

            if controller.canOpenLoginItems {
                Button("Open Login Items") { controller.openLoginItems() }
                    .accessibilityHint("Opens System Settings to approve or inspect Wilted’s login item.")
                    .accessibilityIdentifier("wilted-background-login-items")
            }

            Text(scheduleSummary)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-background-schedules")

            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                HStack {
                    Text("Recent activity")
                        .wiltedFont(.utility)
                        .fontWeight(.semibold)
                    Spacer()
                    Button("Refresh") { controller.refresh() }
                        .buttonStyle(.link)
                        .accessibilityLabel("Refresh processing history")
                        .accessibilityIdentifier("wilted-background-history-refresh")
                }

                if controller.historyIsUnavailable {
                    Text(controller.historyErrorMessage ?? "History could not be read. Refresh to try again.")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.error, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-background-history-error")
                } else if controller.events.isEmpty {
                    Text("No automatic runs yet.")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityIdentifier("wilted-background-history-empty")
                } else {
                    VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                        ForEach(controller.visibleEvents) { event in
                            historyRow(event)
                        }
                    }
                    .accessibilityIdentifier("wilted-background-history-rows")
                    if controller.events.count > 5 {
                        Button(controller.showsAllHistory ? "Show less" : "Show all \(controller.events.count)") {
                            controller.toggleHistoryExpansion()
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("wilted-background-history-expand")
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("wilted-background-history")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-background-settings")
        .task { controller.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { controller.refresh() }
        }
    }

    private var scheduleSummary: String {
        let policy = model.automationSettings.processingPolicy
        let offPeak: String
        switch policy {
        case .offPeak(let window):
            offPeak = "On, \(timeLabel(window.start))–\(timeLabel(window.end))"
        case .immediate, .manual:
            offPeak = "Off"
        }
        let report = model.automationSettings.reportEnabled
            ? "On, \(timeLabel(model.automationSettings.reportTime))" : "Off"
        let guidance = policy.isOffPeak ? "" : "Choose Off-peak above to schedule downloaded episodes.\n"
        return "Saved times\nOff-peak \(offPeak)\nDaily report \(report)\n"
            + guidance + "Set the report time in Feeds & Reports."
    }

    private func timeLabel(_ time: WiltedAutomationLocalTime) -> String {
        let date = Calendar.current.date(from: DateComponents(hour: time.hour, minute: time.minute)) ?? .now
        return date.formatted(date: .omitted, time: .shortened)
    }

    private func timing(for event: WiltedBackgroundHistory.Event) -> String {
        let started = event.startedAt.formatted(date: .abbreviated, time: .shortened)
        guard let end = event.finishedAt, end > event.startedAt else {
            return "\(started) · \(event.displayOutcome)"
        }
        let sameDay = Calendar.current.isDate(event.startedAt, inSameDayAs: end)
        let finished = end.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
        let duration = event.durationTitle.map { " · \($0)" } ?? ""
        return "\(started) – \(finished) · \(event.displayOutcome)\(duration)"
    }

    private func historyRow(_ event: WiltedBackgroundHistory.Event) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.xSmall) {
                Text(event.displayTitle)
                    .wiltedFont(.utility)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Spacer(minLength: WiltedTheme.Spacing.small)
                Text(event.runModeTitle)
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            }
            Text(timing(for: event))
                .wiltedFont(.caption)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            if let reason = event.displayReason {
                Text(reason)
                    .wiltedFont(.caption)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("wilted-background-history-\(event.id.uuidString.lowercased())")
    }
}
