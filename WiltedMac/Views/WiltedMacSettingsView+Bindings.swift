import SwiftUI
import WiltedDomain
import WiltedProducer

extension WiltedMacSettingsView {
    var refreshPolicyBinding: Binding<String> {
        Binding(
            get: { model.automationSettings.refreshPolicy.settingsControlLabel },
            set: { label in
                guard let policy = WiltedAutomationRefreshPolicy.fromSettingsControlLabel(label) else { return }
                replaceAutomationSettings(refreshPolicy: policy)
            }
        )
    }

    var initialMetadataPreset: Binding<Int> {
        Binding(
            get: {
                let count = initialMetadataCountBinding.wrappedValue
                return choosesCustomMetadataCount || ![5, 10].contains(count) ? 0 : count
            },
            set: { preset in
                choosesCustomMetadataCount = preset == 0
                if preset != 0 { initialMetadataCountBinding.wrappedValue = preset }
            }
        )
    }

    var initialMetadataCountBinding: Binding<Int> {
        Binding(
            get: { model.automationSettings.initialEpisodeMetadataCount },
            set: { value in
                guard WiltedAutomationSettings.validInitialEpisodeMetadataCount(value) != nil else { return }
                replaceAutomationSettings(initialEpisodeMetadataCount: value)
            }
        )
    }

    var downloadPolicyBinding: Binding<String> {
        Binding(
            get: { model.automationSettings.downloadPolicy.settingsControlLabel },
            set: { label in
                guard let policy = WiltedAutomationDownloadPolicy.fromSettingsControlLabel(label) else { return }
                replaceAutomationSettings(downloadPolicy: policy)
            }
        )
    }

    var processingPolicyBinding: Binding<String> {
        Binding(
            get: { model.automationSettings.processingPolicy.settingsControlLabel },
            set: { label in
                guard let policy = WiltedAutomationProcessingPolicy.fromSettingsControlLabel(
                    label, window: selectedOffPeakWindow
                ) else { return }
                replaceAutomationSettings(processingPolicy: policy)
            }
        )
    }

    var transcriptPolicyBinding: Binding<String> {
        Binding(
            get: { model.automationSettings.transcriptPolicy.settingsControlLabel },
            set: { label in
                guard let policy = WiltedAutomationTranscriptPolicy.fromSettingsControlLabel(label) else { return }
                replaceAutomationSettings(transcriptPolicy: policy)
            }
        )
    }

    var transcriptionPrecisionBinding: Binding<WiltedAutomationTranscriptionPrecision> {
        Binding(
            get: { model.automationSettings.transcriptionPrecision },
            set: { replaceAutomationSettings(transcriptionPrecision: $0) }
        )
    }

    var removeAdsBinding: Binding<Bool> {
        Binding(get: { model.automationSettings.removeAds }, set: { replaceAutomationSettings(removeAds: $0) })
    }

    var levelVoicesBinding: Binding<Bool> {
        Binding(get: { model.automationSettings.levelVoices },
                set: { replaceAutomationSettings(levelVoices: $0) })
    }

    var autoAddPreparedToLarderBinding: Binding<Bool> {
        Binding(get: { model.automationSettings.autoAddPreparedToLarder },
                set: { replaceAutomationSettings(autoAddPreparedToLarder: $0) })
    }

    var downloadEverythingBinding: Binding<Bool> {
        Binding(get: { model.automationSettings.downloadEverythingOnLarder },
                set: { replaceAutomationSettings(downloadEverythingOnLarder: $0) })
    }

    var prepareEverythingBinding: Binding<Bool> {
        Binding(get: { model.automationSettings.prepareEverythingDownloaded },
                set: { replaceAutomationSettings(prepareEverythingDownloaded: $0) })
    }

    var defaultOffPeakWindow: WiltedAutomationOffPeakWindow {
        let start = WiltedAutomationLocalTime(hour: 22, minute: 0)!
        let end = WiltedAutomationLocalTime(hour: 6, minute: 0)!
        return WiltedAutomationOffPeakWindow(start: start, end: end)!
    }

    var selectedOffPeakWindow: WiltedAutomationOffPeakWindow {
        if case let .offPeak(window) = model.automationSettings.processingPolicy { return window }
        return defaultOffPeakWindow
    }

    var isOffPeakProcessing: Bool {
        model.automationSettings.processingPolicy.isOffPeak
    }

    var offPeakStartBinding: Binding<Date> {
        localTimeBinding(\.start)
    }

    var offPeakEndBinding: Binding<Date> {
        localTimeBinding(\.end)
    }

    private func localTimeBinding(_ keyPath: KeyPath<WiltedAutomationOffPeakWindow, WiltedAutomationLocalTime>) -> Binding<Date> {
        Binding(
            get: {
                let time = selectedOffPeakWindow[keyPath: keyPath]
                return Calendar.current.date(from: DateComponents(hour: time.hour, minute: time.minute)) ?? .now
            },
            set: { date in
                let components = Calendar.current.dateComponents([.hour, .minute], from: date)
                guard let hour = components.hour, let minute = components.minute,
                      let replacement = WiltedAutomationLocalTime(hour: hour, minute: minute) else { return }
                let window = selectedOffPeakWindow
                let start = keyPath == \.start ? replacement : window.start
                let end = keyPath == \.end ? replacement : window.end
                guard let updatedWindow = WiltedAutomationOffPeakWindow(start: start, end: end) else { return }
                replaceAutomationSettings(processingPolicy: .offPeak(updatedWindow))
            }
        )
    }

    func replaceAutomationSettings(
        refreshPolicy: WiltedAutomationRefreshPolicy? = nil,
        downloadPolicy: WiltedAutomationDownloadPolicy? = nil,
        processingPolicy: WiltedAutomationProcessingPolicy? = nil,
        transcriptPolicy: WiltedAutomationTranscriptPolicy? = nil,
        transcriptionModel: WiltedAutomationTranscriptionModel? = nil,
        transcriptionPrecision: WiltedAutomationTranscriptionPrecision? = nil,
        removeAds: Bool? = nil,
        levelVoices: Bool? = nil,
        autoAddPreparedToLarder: Bool? = nil,
        downloadEverythingOnLarder: Bool? = nil,
        prepareEverythingDownloaded: Bool? = nil,
        initialEpisodeMetadataCount: Int? = nil
    ) {
        model.updateAutomationSettings { settings in
            WiltedAutomationSettings(
                refreshPolicy: refreshPolicy ?? settings.refreshPolicy,
                downloadPolicy: downloadPolicy ?? settings.downloadPolicy,
                processingPolicy: processingPolicy ?? settings.processingPolicy,
                transcriptPolicy: transcriptPolicy ?? settings.transcriptPolicy,
                transcriptionModel: transcriptionModel ?? settings.transcriptionModel,
                transcriptionPrecision: transcriptionPrecision ?? settings.transcriptionPrecision,
                removeAds: removeAds ?? settings.removeAds,
                levelVoices: levelVoices ?? settings.levelVoices,
                autoAddPreparedToLarder: autoAddPreparedToLarder ?? settings.autoAddPreparedToLarder,
                downloadEverythingOnLarder: downloadEverythingOnLarder ?? settings.downloadEverythingOnLarder,
                prepareEverythingDownloaded: prepareEverythingDownloaded ?? settings.prepareEverythingDownloaded,
                initialEpisodeMetadataCount: initialEpisodeMetadataCount ?? settings.initialEpisodeMetadataCount,
                autoKeepNewEpisodes: settings.autoKeepNewEpisodes,
                keptLimitPerFeed: settings.keptLimitPerFeed
            ).carryingReports(of: settings)
        }
    }
}
