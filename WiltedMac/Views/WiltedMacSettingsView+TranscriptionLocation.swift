import SwiftUI

extension WiltedMacSettingsView {
    var isCloudTranscriptionSelected: Bool {
        model.automationSettings.transcriptionModel.isCloud
    }

    var transcriptionLocationBinding: Binding<WiltedTranscriptionLocation> {
        Binding(
            get: { model.automationSettings.transcriptionModel.location },
            set: { location in
                switch location {
                // Every choice goes through selectTranscriptionModel, which supersedes a
                // pending Cohere daemon check so an older choice cannot commit later.
                case .onThisMac:
                    guard model.automationSettings.transcriptionModel.isCloud else { return }
                    Task { @MainActor in await model.selectOnThisMac() }
                case .googleCloud:
                    Task { @MainActor in await model.selectTranscriptionModel(.cloud) }
                }
            }
        )
    }

    var localTranscriptionModelBinding: Binding<WiltedAutomationTranscriptionModel> {
        Binding(
            get: {
                let current = model.automationSettings.transcriptionModel
                return current.isCloud ? .parakeet : current
            },
            set: { selection in
                guard selection != .cloud, selection != model.automationSettings.transcriptionModel else { return }
                Task { @MainActor in await model.selectTranscriptionModel(selection) }
            }
        )
    }

    /// The line under the Transcription choice for episodes already waiting, or nil
    /// when none wait. Queued episodes take the setting when they start (W-INV-054).
    static func queuedTranscriptionText(count: Int, location: WiltedTranscriptionLocation) -> String? {
        guard count > 0 else { return nil }
        let place = location == .googleCloud ? "Google Cloud" : "this Mac"
        let noun = count == 1 ? "queued episode" : "queued episodes"
        return "\(count) \(noun) will transcribe on \(place)."
    }

    var queuedTranscriptionLine: String? {
        Self.queuedTranscriptionText(
            count: model.preparationCounts.waiting,
            location: model.automationSettings.transcriptionModel.location)
    }

    var transcriptionLocationControls: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            transcriptionLocationChoice
            if let line = queuedTranscriptionLine {
                WiltedQueuedTranscriptionLine(text: line)
            }
        }
    }

    private var transcriptionLocationChoice: some View {
        HStack(alignment: .center, spacing: WiltedTheme.Spacing.small) {
            Text("Transcription")
            HStack(spacing: WiltedTheme.Spacing.medium) {
                ForEach(WiltedTranscriptionLocation.allCases) { location in
                    let selected = model.automationSettings.transcriptionModel.location == location
                    Button {
                        transcriptionLocationBinding.wrappedValue = location
                    } label: {
                        HStack(spacing: WiltedTheme.Spacing.xSmall) {
                            Image(systemName: selected ? "circle.inset.filled" : "circle")
                                .accessibilityHidden(true)
                            Text(location.settingsControlLabel)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(location == .googleCloud && !model.isCloudTranscriptionAvailable)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("wilted-automation-transcription-location-\(location.rawValue)")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-automation-transcription-location")
    }
}

// MARK: - Google Cloud spending limits

extension WiltedMacSettingsView {
    /// The two Google Cloud spending limits, below the transcription status where
    /// the owner who chose Cloud looks for them. The defaults are the model's;
    /// each step is saved at once through `setCloudCaps`.
    var cloudSpendLimitControls: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            cloudCapStepper(
                title: "Cloud limit per window", amount: model.automationSettings.cloudSpendCaps.perWindowUSD,
                step: WiltedMacModel.cloudWindowCapStep, identifier: "wilted-automation-cloud-window-cap",
                help: "The most one off-peak window may spend on Google Cloud. Jobs that would pass it wait for the next window.",
                set: { model.setCloudCaps(windowUSD: $0) })
            cloudCapStepper(
                title: "Cloud limit per 30 days", amount: model.automationSettings.cloudSpendCaps.perThirtyDaysUSD,
                step: WiltedMacModel.cloudRollingCapStep, identifier: "wilted-automation-cloud-rolling-cap",
                help: "The most Wilted may spend on Google Cloud in any 30 days, whenever the work runs. A job counts at its worst case until it finishes.",
                set: { model.setCloudCaps(rollingUSD: $0) })
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-automation-cloud-caps")
    }

    private func cloudCapStepper(
        title: String, amount: Double, step: Double, identifier: String, help: String,
        set: @escaping (Double) -> Void
    ) -> some View {
        Stepper(
            value: Binding(get: { amount }, set: set), in: WiltedMacModel.cloudCapRange, step: step
        ) {
            HStack {
                Text(title)
                Spacer(minLength: WiltedTheme.Spacing.small)
                Text(WiltedCloudSpendRefusal.money(amount)).monospacedDigit()
            }
        }
        .help(help)
        .accessibilityValue(WiltedCloudSpendRefusal.money(amount))
        .accessibilityIdentifier(identifier)
    }
}

/// The quiet note under the Transcription choice, in the Settings caption style.
private struct WiltedQueuedTranscriptionLine: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .wiltedFont(.utility)
            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            .fixedSize(horizontal: false, vertical: true)
    }
}
