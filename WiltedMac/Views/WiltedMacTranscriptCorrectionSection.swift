import SwiftUI
import WiltedProducer

/// Standalone Settings card for transcript name-and-spelling correction:
/// independent destination choice (`This Mac (Gemma 4 E4B)` or a cloud provider),
/// on/off switch, per-provider model and thinking level, narrow readiness,
/// local and cloud disclosures, and the cloud confirmation sheet.
struct WiltedMacTranscriptCorrectionSection: View {
    let correction: WiltedMacTranscriptCorrectionSettings
    @Environment(\.colorScheme) private var colorScheme

    private var help: WiltedMacHelpContent {
        WiltedMacHelpContent(
            title: "Name and spelling correction",
            text: "Local correction stays on this Mac. It needs Gemma 4 E4B already installed, which Wilted does not download. A missing model or 4-minute timeout leaves the transcript unchanged. Gemma may unload the speech model until transcription reloads it. Cloud correction sends the title, show notes, and timed transcript in two requests for every eligible preparation or Prepare Again, across all shows regardless of ad-finding settings. Requests are outside ad finding's daily limit. Your provider may bill for them. Falling back to original audio sends no extra pair."
        )
    }

    var body: some View {
        WiltedSettingsCard(title: "Name and spelling correction") {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                Toggle("Correct names and spellings in transcripts", isOn: Binding(
                    get: { correction.isEnabled },
                    set: { correction.setEnabled($0) }
                ))
                .accessibilityIdentifier("wilted-transcript-correction-toggle")

                if let switchMessage = correction.switchMessage {
                    Text(switchMessage)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-switch-message")
                }

                Picker("Run on", selection: Binding(
                    get: { correction.destinationChoice },
                    set: { correction.selectDestinationChoice($0) }
                )) {
                    if correction.destinationChoice == .unconfigured {
                        Text("Not selected")
                            .tag(WiltedMacTranscriptCorrectionSettings.DestinationChoice.unconfigured)
                    }
                    if correction.destinationChoice == .unsupported {
                        Text("Unavailable (unsupported setting)")
                            .tag(WiltedMacTranscriptCorrectionSettings.DestinationChoice.unsupported)
                    }
                    Section("On this Mac") {
                        Text(WiltedMacTranscriptCorrectionSettings.localDisplayName)
                            .tag(WiltedMacTranscriptCorrectionSettings.DestinationChoice.local)
                    }
                    Section("Command-line tools") {
                        ForEach(WiltedMacTranscriptCorrectionSettings.commandLineProviders) { provider in
                            Text(provider.displayName)
                                .tag(WiltedMacTranscriptCorrectionSettings.DestinationChoice.provider(provider))
                        }
                    }
                    Section("Provider keys") {
                        ForEach(WiltedMacTranscriptCorrectionSettings.keyProviders) { provider in
                            Text(provider.displayName)
                                .tag(WiltedMacTranscriptCorrectionSettings.DestinationChoice.provider(provider))
                        }
                    }
                }
                .accessibilityIdentifier("wilted-transcript-correction-destination-picker")

                if let warning = correction.unsupportedValueWarning {
                    Text(warning)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-unsupported-warning")
                }

                HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.small) {
                    if correction.destination == .local, correction.localModelAvailability == .checking {
                        WiltedLoadingMotif(size: .compact)
                    }
                    Text(correction.readinessText)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(
                            correction.isReadinessDegraded ? .degraded : .secondaryText,
                            scheme: colorScheme
                        ))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-readiness")
                    if correction.destination == .local {
                        Spacer(minLength: WiltedTheme.Spacing.small)
                        Button("Check again") {
                            Task { await correction.refreshLocalModelAvailability() }
                        }
                        .controlSize(.small)
                        .disabled(correction.localModelAvailability == .checking)
                        .accessibilityIdentifier("wilted-transcript-correction-local-recheck")
                    }
                }

                if let offStatus = correction.offStatusText {
                    Text(offStatus)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-off-status")
                }

                if correction.showsCloudModelControls {
                    Divider()

                    if correction.usesTypedModel {
                        HStack(spacing: WiltedTheme.Spacing.small) {
                            TextField("Model id", text: Binding(
                                get: { correction.typedModel },
                                set: { correction.typedModel = $0 }
                            ))
                            .accessibilityIdentifier("wilted-transcript-correction-model-field")

                            Button("Save") {
                                correction.saveTypedModel()
                            }
                            .disabled(correction.typedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("wilted-transcript-correction-model-save")
                        }
                    } else {
                        Picker("Model", selection: Binding(
                            get: { correction.model },
                            set: { correction.setModel($0) }
                        )) {
                            ForEach(correction.modelChoices) { info in
                                Text(info.displayName).tag(info.id)
                            }
                        }
                        .accessibilityIdentifier("wilted-transcript-correction-model-picker")
                    }

                    if let message = correction.typedModelMessage {
                        Text(message)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("wilted-transcript-correction-model-message")
                    }

                    if !correction.model.isEmpty {
                        Picker("Thinking level", selection: Binding(
                            get: { correction.level },
                            set: { correction.setLevel($0) }
                        )) {
                            ForEach(correction.levelChoices, id: \.self) { level in
                                Text(correction.levelLabel(level)).tag(level)
                            }
                        }
                        .accessibilityIdentifier("wilted-transcript-correction-level-picker")
                    }

                    if let message = correction.levelMessage {
                        Text(message)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("wilted-transcript-correction-level-message")
                    }
                }

                if let localDisclosure = correction.localDisclosureText {
                    Divider()
                    Text(localDisclosure)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-local-disclosure")
                }

                if let cloudDisclosure = correction.cloudDisclosureText {
                    Divider()
                    Text(cloudDisclosure)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-cloud-disclosure")
                }

                if let googleCloudNote = correction.googleCloudServicesNote {
                    Divider()
                    Text(googleCloudNote)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-cloud-services-note")
                }
            }
            .controlSize(.small)
        }
        .overlay(alignment: .topTrailing) {
            WiltedMacHelpButton(content: help, identifier: "wilted-transcript-correction-help")
                .padding(WiltedTheme.Spacing.medium)
        }
        .task(id: correction.destination == .local) {
            if correction.destination == .local, correction.localModelAvailability == .checking {
                await correction.refreshLocalModelAvailability()
            }
        }
        .sheet(isPresented: Binding(
            get: { correction.isConfirmingCloudDestination },
            set: { if !$0 { correction.cancelCloudDestination() } }
        )) {
            WiltedMacTranscriptCorrectionConfirmSheet(correction: correction)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-transcript-correction-controls")
    }
}

/// Confirmation sheet shown before enabling or changing to a cloud correction destination.
struct WiltedMacTranscriptCorrectionConfirmSheet: View {
    let correction: WiltedMacTranscriptCorrectionSettings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            Text(correction.confirmationTitle)
                .wiltedFont(.title)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                ForEach(Array(correction.confirmationParagraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(paragraph)
                        .wiltedFont(.body)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 0)

            HStack {
                Button("Cancel") {
                    correction.cancelCloudDestination()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("wilted-transcript-correction-sheet-cancel")

                Spacer()

                Button(correction.confirmationActionTitle) {
                    correction.confirmCloudDestination()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("wilted-transcript-correction-sheet-confirm")
            }
        }
        .padding(WiltedTheme.Spacing.large)
        .frame(width: 480, height: 380)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-transcript-correction-sheet")
    }
}
