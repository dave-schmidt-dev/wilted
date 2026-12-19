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
                    Task { @MainActor in await model.selectTranscriptionModel(.parakeet) }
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

    var transcriptionLocationControls: some View {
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
