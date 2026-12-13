import SwiftUI
import WiltedLibrary

struct LibraryCloudSettingsView: View {
    @ObservedObject var model: LibraryAppModel
    @ObservedObject private var cloudState: LibraryCloudState
    @Environment(\.colorScheme) private var colorScheme
    private var summary: CloudPreparationSettingsSummary { model.cloudPreparationSettingsSummary }

    init(model: LibraryAppModel) {
        self.model = model
        _cloudState = ObservedObject(wrappedValue: model.cloudState)
    }

    var body: some View {
        WiltedSettingsCard(title: "Podcast preparation") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.small) {
                    if cloudState.refreshing { ProgressView().controlSize(.small) }
                    Text(summary.statusLine)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-library-cloud-preparation-status")
                }
                if let feedLine = summary.feedLine {
                    Text(feedLine)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-library-cloud-preparation-feed")
                }
                if let reason = summary.reason {
                    Text(reason)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-library-cloud-preparation-reason")
                }
                if model.canRefreshCloudPreparationSettings && !cloudState.refreshing {
                    Button {
                        Task { await model.refreshCloudPreparationSettings() }
                    } label: {
                        Label("Refresh cloud status", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity, minHeight: WiltedTheme.Spacing.minimumTouchTarget,
                                   alignment: .leading)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("wilted-library-cloud-preparation-refresh-cloud-status")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-library-cloud-preparation-settings")
    }
}
