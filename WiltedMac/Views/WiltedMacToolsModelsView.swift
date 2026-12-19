import Foundation
import SwiftUI

/// Settings > Library & Sync > Tools & Models.
struct WiltedMacToolsModelsView: View {
    let model: WiltedMacModel
    var assetsOverride: WiltedManagedAssets? = nil
    @State private var showsBenchmarkDetails: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(
        model: WiltedMacModel,
        assetsOverride: WiltedManagedAssets? = nil,
        showsBenchmarkDetailsInitially: Bool = false
    ) {
        self.model = model
        self.assetsOverride = assetsOverride
        _showsBenchmarkDetails = State(initialValue: showsBenchmarkDetailsInitially)
    }

    private var assets: WiltedManagedAssets { assetsOverride ?? model.managedAssets }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.large) {
            transcriptionModelCard
            managedAssetsCard
        }
        // The card is visible while an earlier section of the same tab is still the current
        // one, so check on appearance too, not only on arrival at this section.
        .task(id: model.settingsSection == .toolsAndModels) {
            await assets.refresh()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-managed-assets")
    }

    private var transcriptionModelCard: some View {
        WiltedSettingsCard(title: "Transcription model") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                ForEach(Array(WiltedAutomationTranscriptionModel.localCases.enumerated()), id: \.element.id) { index, option in
                    if index > 0 { Divider() }
                    transcriptionModelOptionRow(option)
                }

                Divider()

                DisclosureGroup("Details", isExpanded: $showsBenchmarkDetails) {
                    VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                        ForEach(
                            Array(WiltedAutomationTranscriptionModel.benchmarkSummaryLines.enumerated()),
                            id: \.offset
                        ) { _, line in
                            Text(line)
                                .wiltedFont(.utility)
                                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, WiltedTheme.Spacing.xSmall)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("wilted-transcription-model-details-content")
                }
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                .accessibilityIdentifier("wilted-transcription-model-details")
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Transcription model")
            .accessibilityIdentifier("wilted-transcription-model-selector")
        }
    }

    private func transcriptionModelOptionRow(_ option: WiltedAutomationTranscriptionModel) -> some View {
        let isSelected = model.automationSettings.transcriptionModel == option
        let availability = assets.availability(for: option)
        return VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: WiltedTheme.Spacing.medium) {
                    optionChoiceButton(option, isSelected: isSelected, availability: availability)
                    Spacer(minLength: WiltedTheme.Spacing.small)
                    optionTrailingControls(option, isSelected: isSelected, availability: availability, compact: false)
                }
                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                    optionChoiceButton(option, isSelected: isSelected, availability: availability)
                    optionTrailingControls(option, isSelected: isSelected, availability: availability, compact: true)
                        .padding(.leading, WiltedTheme.Spacing.large)
                }
            }

            if option == .parakeet {
                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                    Text(WiltedAutomationTranscriptionPrecision.listenerNote)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcription-model-parakeet-precision-note")
                    Button("Listening > Preparing") {
                        model.settingsSection = .preparing
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Open Listening > Preparing to choose 16-bit or 8-bit Parakeet precision.")
                    .accessibilityHint("Opens Listening, Preparing in Settings")
                    .accessibilityIdentifier("wilted-transcription-model-preparing-link")
                }
                .padding(.leading, WiltedTheme.Spacing.large)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-transcription-model-row-\(option.rawValue)")
    }

    private func optionChoiceButton(
        _ option: WiltedAutomationTranscriptionModel,
        isSelected: Bool,
        availability: WiltedManagedAssets.SelectorAvailability
    ) -> some View {
        Button {
            Task { await model.selectTranscriptionModel(option, managedAssets: assets) }
        } label: {
            HStack(alignment: .top, spacing: WiltedTheme.Spacing.small) {
                Image(systemName: isSelected ? "circle.inset.filled" : "circle")
                    .foregroundStyle(
                        isSelected
                            ? WiltedTheme.color(.wiltedLeaf, scheme: colorScheme)
                            : WiltedTheme.color(.secondaryText, scheme: colorScheme)
                    )
                    .font(.system(size: 13))
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.settingsControlLabel)
                        .wiltedFont(.body)
                        .fontWeight(.semibold)
                        .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(option.settingsCaption)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onKeyPress(.upArrow) {
            Task { await model.selectTranscriptionModel(.parakeet, managedAssets: assets) }
            return .handled
        }
        .onKeyPress(.downArrow) {
            Task { await model.selectTranscriptionModel(.cohere2BQ4, managedAssets: assets) }
            return .handled
        }
        .accessibilityLabel("\(option.settingsControlLabel). \(option.settingsCaption)")
        .accessibilityValue(choiceAccessibilityValue(option, isSelected: isSelected, availability: availability))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("wilted-transcription-model-choice-\(option.rawValue)")
    }

    @ViewBuilder
    private func optionTrailingControls(
        _ option: WiltedAutomationTranscriptionModel,
        isSelected: Bool,
        availability: WiltedManagedAssets.SelectorAvailability,
        compact: Bool
    ) -> some View {
        VStack(alignment: compact ? .leading : .trailing, spacing: WiltedTheme.Spacing.xSmall) {
            if isSelected {
                Text(activeBadgeText(for: option))
                    .wiltedFont(.utility)
                    .fontWeight(.medium)
                    .foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                    .accessibilityLabel("Active model, \(activeBadgeAccessibilityText(for: option))")
                    .accessibilityIdentifier("wilted-transcription-model-active-\(option.rawValue)")
            }

            switch availability {
            case .checking:
                HStack(spacing: WiltedTheme.Spacing.xSmall) {
                    WiltedLoadingMotif(size: .compact)
                    Text("Checking…")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
            case .ready:
                EmptyView()
            case let .missing(downloadBytes):
                let formatted = WiltedManagedAssets.formattedSize(downloadBytes)
                HStack(spacing: WiltedTheme.Spacing.small) {
                    Text(formatted)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityLabel("Download size, \(formatted)")
                        .accessibilityIdentifier("wilted-transcription-model-size-\(option.rawValue)")
                    Button("Download") {
                        Task { await model.downloadParakeetModel(managedAssets: assets) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Download \(option.settingsControlLabel)")
                    .accessibilityHint("Downloads \(option.settingsControlLabel)")
                    .accessibilityIdentifier("wilted-transcription-model-download-\(option.rawValue)")
                }
            case let .downloading(progress, _):
                let clamped = min(1, max(0, progress))
                let percent = Int((clamped * 100).rounded())
                HStack(spacing: WiltedTheme.Spacing.small) {
                    ProgressView(value: clamped)
                        .tint(WiltedTheme.color(.progress, scheme: colorScheme))
                        .frame(minWidth: 96, idealWidth: 140, maxWidth: 180)
                    Text("\(percent)%")
                        .wiltedFont(.utility)
                        .monospacedDigit()
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    Button("Cancel") {
                        model.cancelParakeetModelDownload(managedAssets: assets)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Cancel downloading \(option.settingsControlLabel)")
                    .accessibilityHint("Cancels downloading \(option.settingsControlLabel)")
                    .accessibilityIdentifier("wilted-transcription-model-cancel-\(option.rawValue)")
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Downloading \(option.settingsControlLabel), \(percent) percent")
                .accessibilityIdentifier("wilted-transcription-model-progress-\(option.rawValue)")
            case let .failed(message, _):
                VStack(alignment: compact ? .leading : .trailing, spacing: WiltedTheme.Spacing.xSmall) {
                    Text(message)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                        .multilineTextAlignment(compact ? .leading : .trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcription-model-error-\(option.rawValue)")
                    Button("Retry") {
                        Task { await model.downloadParakeetModel(managedAssets: assets) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Retry downloading \(option.settingsControlLabel)")
                    .accessibilityHint("Retries downloading \(option.settingsControlLabel)")
                    .accessibilityIdentifier("wilted-transcription-model-retry-\(option.rawValue)")
                }
            case let .cohereUnavailable(reason):
                cohereUnavailableControls(option, reason: reason, compact: compact)
            }
        }
    }

    /// Cohere is installed outside Wilted. The row names the state and the exact command,
    /// as text the owner can select or copy, and offers a re-check.
    private func cohereUnavailableControls(
        _ option: WiltedAutomationTranscriptionModel,
        reason: WiltedManagedAssets.CohereUnavailableReason,
        compact: Bool
    ) -> some View {
        VStack(alignment: compact ? .leading : .trailing, spacing: WiltedTheme.Spacing.xSmall) {
            Text(Self.cohereStateText(reason))
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                .multilineTextAlignment(compact ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-transcription-model-state-\(option.rawValue)")
            Text(WiltedManagedAssets.cohereInstallCommand)
                .wiltedFont(.utility)
                .monospaced()
                .textSelection(.enabled)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                .multilineTextAlignment(compact ? .leading : .trailing)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Install command, \(WiltedManagedAssets.cohereInstallCommand)")
                .accessibilityIdentifier("wilted-transcription-model-install-command-\(option.rawValue)")
            HStack(spacing: WiltedTheme.Spacing.small) {
                Button("Copy command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(WiltedManagedAssets.cohereInstallCommand, forType: .string)
                }
                .help("Copy the install command")
                .accessibilityHint("Copies the command that installs \(option.settingsControlLabel)")
                .accessibilityIdentifier("wilted-transcription-model-copy-command-\(option.rawValue)")
                Button("Check again") {
                    Task { await assets.refresh() }
                }
                .help("Ask the speech service again whether \(option.settingsControlLabel) is installed")
                .accessibilityHint("Rechecks \(option.settingsControlLabel) in the speech service")
                .accessibilityIdentifier("wilted-transcription-model-recheck-\(option.rawValue)")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private static func cohereStateText(_ reason: WiltedManagedAssets.CohereUnavailableReason) -> String {
        switch reason {
        case .notInstalled: "Not installed. Run this command in Terminal, then check again."
        case .partial: "Partly installed. Run this command in Terminal to finish, then check again."
        case .invalid: "Installed files are damaged. Run this command in Terminal to repair them, then check again."
        case .daemonUpdateRequired: "Speech worker update required. Reopen Wilted, then check again. If Cohere is not installed, run this command in Terminal."
        case .daemonUnreachable: "Speech service not running. Start it, install with this command if needed, then check again."
        }
    }

    private func activeBadgeText(for option: WiltedAutomationTranscriptionModel) -> String {
        switch option {
        case .parakeet:
            "Active · \(model.automationSettings.transcriptionPrecision.settingsControlLabel)"
        case .cohere2BQ4, .cloud:
            "Active"
        }
    }

    private func activeBadgeAccessibilityText(for option: WiltedAutomationTranscriptionModel) -> String {
        switch option {
        case .parakeet:
            "\(option.settingsControlLabel), \(model.automationSettings.transcriptionPrecision.settingsControlLabel)"
        case .cohere2BQ4, .cloud:
            option.settingsControlLabel
        }
    }

    private func choiceAccessibilityValue(
        _ option: WiltedAutomationTranscriptionModel,
        isSelected: Bool,
        availability: WiltedManagedAssets.SelectorAvailability
    ) -> String {
        let prefix = isSelected ? "Active model" : "Not selected"
        return switch availability {
        case .checking:
            "\(prefix), checking files"
        case .ready:
            "\(prefix), ready"
        case let .missing(bytes):
            "\(prefix), \(WiltedManagedAssets.formattedSize(bytes)) download required"
        case let .downloading(progress, _):
            "\(prefix), downloading \(Int((min(1, max(0, progress)) * 100).rounded())) percent"
        case let .failed(message, _):
            "\(prefix), download failed: \(message)"
        case let .cohereUnavailable(reason):
            "Unavailable, \(Self.cohereStateText(reason))"
        }
    }

    private var managedAssetsCard: some View {
        WiltedSettingsCard(title: "On this Mac") {
            Text("Wilted can download Parakeet here. Cohere 2B Q4 is installed with the command shown under Transcription model. 8-bit Parakeet transcription reuses the same Parakeet files; Remove deletes only Wilted’s verified Parakeet copy.")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-managed-assets-purpose")

            ForEach(assets.rows) { row in
                Divider()
                WiltedMacManagedAssetRow(
                    row: row,
                    onDownload: { await assets.download(row.id) },
                    onCancel: { assets.cancel(row.id) },
                    onRemove: { await assets.remove(row.id) }
                )
            }
        }
    }
}

/// Displays only the status and actions supplied by the managed asset store.
struct WiltedMacManagedAssetRow: View {
    let row: WiltedManagedAssets.Row
    var onDownload: @MainActor () async -> Void = {}
    var onCancel: @MainActor () -> Void = {}
    var onRemove: @MainActor () async -> Void = {}
    @Environment(\.colorScheme) private var colorScheme
    @State private var isConfirmingRemoval = false
    @State private var isRemoving = false

    private var progressFraction: Double? {
        guard let progress = row.progress, progress.isFinite else { return nil }
        return min(1, max(0, progress))
    }

    private var sizeLabel: String? {
        guard progressFraction == nil, let bytes = row.bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var downloadLabel: String {
        return row.status == "Available in shared Hugging Face cache" ? "Make a Wilted copy" : "Download"
    }

    private var downloadHelp: String {
        return row.status == "Available in shared Hugging Face cache"
            ? "Verify and copy the shared model for Wilted"
            : "Download \(row.title)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            Text(row.title)
                .wiltedFont(.body)
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-managed-asset-title-\(row.id)")
            Text(row.detail)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-managed-asset-detail-\(row.id)")

            HStack(spacing: WiltedTheme.Spacing.small) {
                if row.status == "Checking…" || isRemoving {
                    WiltedLoadingMotif(size: .compact)
                }
                Text(row.status)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityLabel("Status, \(row.status)")
                    .accessibilityIdentifier("wilted-managed-asset-status-\(row.id)")
                if let sizeLabel {
                    Text(sizeLabel)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityLabel("Size, \(sizeLabel)")
                        .accessibilityIdentifier("wilted-managed-asset-size-\(row.id)")
                }
            }

            if let progressFraction {
                HStack(spacing: WiltedTheme.Spacing.small) {
                    ProgressView(value: progressFraction)
                        .tint(WiltedTheme.color(.progress, scheme: colorScheme))
                        .frame(maxWidth: 240)
                    Text("\(Int((progressFraction * 100).rounded()))%")
                        .wiltedFont(.utility)
                        .monospacedDigit()
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Download progress for \(row.title)")
                .accessibilityValue("\(Int((progressFraction * 100).rounded())) percent")
                .accessibilityIdentifier("wilted-managed-asset-progress-\(row.id)")
            }

            HStack(spacing: WiltedTheme.Spacing.small) {
                if row.canDownload {
                    Button(downloadLabel) { Task { await onDownload() } }
                        .help(downloadHelp)
                        .accessibilityHint(downloadHelp)
                        .accessibilityIdentifier("wilted-managed-asset-download-\(row.id)")
                }
                if row.canCancel {
                    Button("Cancel", action: onCancel)
                        .help("Cancel downloading \(row.title)")
                        .accessibilityHint("Cancels downloading \(row.title)")
                        .accessibilityIdentifier("wilted-managed-asset-cancel-\(row.id)")
                }
                if row.canRemove {
                    Button("Remove") { isConfirmingRemoval = true }
                        .disabled(isRemoving)
                        .help("Remove \(row.title) from this Mac")
                        .accessibilityHint("Removes \(row.title) from this Mac")
                        .accessibilityIdentifier("wilted-managed-asset-remove-\(row.id)")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-managed-asset-\(row.id)")
        .alert("Remove \(row.title)?", isPresented: $isConfirmingRemoval) {
            Button("Remove", role: .destructive) {
                Task {
                    isRemoving = true
                    await onRemove()
                    isRemoving = false
                }
            }
            .accessibilityIdentifier("wilted-managed-asset-confirm-remove-\(row.id)")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("wilted-managed-asset-cancel-remove-\(row.id)")
        } message: {
            Text("This deletes Wilted’s verified copy from this Mac. You can download it again later.")
        }
    }
}
