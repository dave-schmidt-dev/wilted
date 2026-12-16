import SwiftUI
import WiltedProducer

/// The transcript name-and-spelling correction's switch, model and
/// thinking-level controls, shown in the chosen provider's row directly
/// under the ad-finding model section.
struct WiltedMacTranscriptCorrectionSection: View {
    let correction: WiltedMacTranscriptCorrectionSettings
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            Text("Name and spelling correction")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))

            Toggle("Correct names and spellings in transcripts", isOn: Binding(
                get: { correction.isEnabled },
                set: { correction.isEnabled = $0 }
            ))
            .accessibilityIdentifier("wilted-transcript-correction-toggle")

            if correction.isEnabled {
                if correction.usesTypedModel {
                    VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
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
                        if let message = correction.typedModelMessage {
                            Text(message)
                                .wiltedFont(.utility)
                                .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("wilted-transcript-correction-model-message")
                        }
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

                Picker("Thinking level", selection: Binding(
                    get: { correction.level },
                    set: { correction.setLevel($0) }
                )) {
                    ForEach(correction.levelChoices, id: \.self) { level in
                        Text(correction.levelLabel(level)).tag(level)
                    }
                }
                .accessibilityIdentifier("wilted-transcript-correction-level-picker")

                if let message = correction.levelMessage {
                    Text(message)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.degraded, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-transcript-correction-level-message")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-transcript-correction-controls")
    }
}
