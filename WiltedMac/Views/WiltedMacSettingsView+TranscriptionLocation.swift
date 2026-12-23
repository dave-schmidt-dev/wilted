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

    /// The status line under Google Cloud transcription, naming both Gemini
    /// for episodes Google downloads and the Mac's chosen provider for the rest.
    static func cloudTranscriptionStatusText(
        macProviderName: String, hasGoogleAIConsent: Bool
    ) -> String {
        if hasGoogleAIConsent {
            return "Episodes Google downloads are transcribed with Parakeet on Google Cloud, where Google's Gemini finds ads and corrects spelling. \(macProviderName) still finds ads in episodes already on this Mac."
        }
        return "Episodes are transcribed with Parakeet on Google Cloud. \(macProviderName) still finds ads in episodes already on this Mac."
    }

    var cloudTranscriptionStatusText: String {
        Self.cloudTranscriptionStatusText(
            macProviderName: model.providers.provider.displayName,
            hasGoogleAIConsent: model.hasGoogleAIConsent)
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

// MARK: - Google Cloud spending limit

extension WiltedMacSettingsView {
    /// The 30-day Google Cloud spending limit, below the transcription status
    /// where the owner who chose Cloud looks for it. The default is the
    /// model's; each step is saved at once through `setCloudCaps`.
    var cloudSpendLimitControls: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            cloudCapStepper(
                title: "Cloud limit per 30 days", amount: model.automationSettings.cloudSpendCaps.perThirtyDaysUSD,
                step: WiltedMacModel.cloudRollingCapStep, identifier: "wilted-automation-cloud-rolling-cap",
                help: "The most Wilted may spend on Google Cloud in any 30 days. When the limit is reached, this Mac takes over.",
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

/// One-time confirmation for Google's Gemini to find ads and correct spelling
/// on episodes Google downloads.
struct WiltedMacGoogleAIConsentSheet: View {
    let model: WiltedMacModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            Text(WiltedGoogleAIConsent.title)
                .wiltedFont(.title)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                ForEach(
                    Array(WiltedGoogleAIConsent.paragraphs(
                        macProviderName: model.providers.provider.displayName
                    ).enumerated()),
                    id: \.offset
                ) { _, paragraph in
                    Text(paragraph)
                        .wiltedFont(.body)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Button(WiltedGoogleAIConsent.declineButtonTitle) {
                    model.declineGoogleAIConsent()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("wilted-google-ai-consent-decline")

                Spacer()

                Button(WiltedGoogleAIConsent.confirmButtonTitle) {
                    model.confirmGoogleAIConsent()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("wilted-google-ai-consent-confirm")
            }
        }
        .padding(WiltedTheme.Spacing.large)
        .frame(width: 480)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-google-ai-consent-sheet")
    }
}
