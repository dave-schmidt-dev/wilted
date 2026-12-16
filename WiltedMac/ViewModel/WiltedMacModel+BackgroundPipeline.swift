import Foundation

#if canImport(WiltedProducer)
import WiltedProducer

extension WiltedMacModel {
    /// Builds the same preparation pipeline for the foreground and the
    /// after-quit path. The helper suppresses UI-only request-count refreshes.
    func configurePreparationPipeline(_ configuredStore: LocalLibraryStore?, background: Bool) {
        let injectedLabellingServices = podcastLabellingServicesFactory?()
        let syntheticRunner = background && podcastPipelineRunnerFactory != nil
        let correctionPreferences = TranscriptCorrectionPreferences(
            preferences: injectedLabellingServices?.preferences.preferences ?? preferences)
        let labellingServices: PodcastLabellingServices?
        if let injectedLabellingServices {
            labellingServices = injectedLabellingServices
        } else if fixtureMode || Self.hostsTests || syntheticRunner {
            labellingServices = nil
        } else {
            let labellerPreferences = AdLabellerPreferences(preferences: preferences)
            let keyStore = background ? ActiveProviderKeyStore(preferences: labellerPreferences) { provider in
                KeychainLabellerKeyStore(provider: provider, allowsUserInteraction: false)
            } : adLabellerKeyStore
            let labellerCounter = LabellerRequestCounter(preferences: preferences, onRequestRecorded: { [weak self] in
                guard !background else { return }
                Task { @MainActor [weak self] in self?.adFinding.refreshRequestCount() }
            })
            let labellerSender: any LabellerSending = ConfiguredLabellerSender(
                preferences: labellerPreferences,
                keyStore: keyStore
            )
            labellingServices = PodcastLabellingServices(
                preferences: labellerPreferences,
                counter: labellerCounter,
                keyStore: keyStore,
                sender: labellerSender
            )
        }
        podcastPreparationPipeline = fixtureMode ? nil : configuredStore.map { store in
            if let podcastPipelineRunnerFactory {
                return PodcastPreparationPipeline(
                    store: store,
                    workDirectory: mediaDirectory.appendingPathComponent("preparation", isDirectory: true),
                    runner: podcastPipelineRunnerFactory(),
                    removeAds: removesAdvertisements,
                    labelling: labellingServices,
                    transcriptCorrectionPreferences: correctionPreferences
                )
            }
            return PodcastPreparationPipeline(
                store: store,
                workDirectory: mediaDirectory.appendingPathComponent("preparation", isDirectory: true),
                removeAds: removesAdvertisements,
                labelling: labellingServices,
                transcriptCorrectionPreferences: correctionPreferences
            )
        }
    }
}
#endif
