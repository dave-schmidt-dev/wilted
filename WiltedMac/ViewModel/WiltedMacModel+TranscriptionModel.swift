import Foundation
import WiltedProducer

extension WiltedMacModel {
    /// The owner config written by `scripts/cloud-transcription.py`, beside the
    /// library. In production that is `~/Library/Application Support/Wilted`;
    /// tests inject a temporary state directory through the model.
    var cloudTranscriptionConfigURL: URL {
        WiltedCloudConfig.url(in: libraryURL.deletingLastPathComponent())
    }

    var cloudTranscriptionConfiguration: PodcastCloudTranscriptionConfig? {
        WiltedCloudConfig.current(at: cloudTranscriptionConfigURL)
    }

    var isCloudTranscriptionAvailable: Bool {
        cloudTranscriptionConfiguration != nil
    }

    /// The policy a run uses, resolved when its processing starts: the
    /// admitted snapshot with its transcription fields taken from `settings`
    /// (the current Transcription setting) and, for Google Cloud, the current
    /// config. Queued work never fixes where it transcribes, except a ticket
    /// carrying `cloudLimitTakeover`, which stays on this Mac (using
    /// `lastLocalTranscriptionModel`, or Parakeet if unavailable) even while
    /// Google Cloud remains selected. A snapshot naming a model this build does
    /// not know is returned unchanged so it still fails before any worker call.
    /// Cloud with no valid config throws `WiltedCloudNotSetUp` and never falls
    /// back to a local model.
    func runPolicy(
        resolving admitted: PodcastPreparationPolicySnapshot,
        settings: WiltedAutomationSettings,
        localTakeoverModel: WiltedAutomationTranscriptionModel? = nil
    ) throws -> PodcastPreparationPolicySnapshot {
        guard admitted.unrecognizedTranscriptionModel == nil else { return admitted }
        if admitted.isCloudLimitTakeover, settings.transcriptionModel.isCloud {
            let local = (localTakeoverModel ?? cachedLocalTakeoverModel()).podcastModel
            return admitted.resolvedForRun(
                transcriptionModel: local, precision: settings.transcriptionPrecision.podcastPrecision,
                cloudTranscription: nil, cloudLimitTakeover: true)
        }
        let model = settings.transcriptionModel.podcastModel
        var cloud: PodcastCloudTranscriptionConfig?
        if model == .cloud {
            guard let config = cloudTranscriptionConfiguration else { throw WiltedCloudNotSetUp() }
            cloud = config
        }
        return admitted.resolvedForRun(
            transcriptionModel: model, precision: settings.transcriptionPrecision.podcastPrecision,
            cloudTranscription: cloud)
    }

    /// Selects the transcription model for future podcast preparations.
    ///
    /// Cohere 2B Q4 is installed outside Wilted. It is selectable only when the speech
    /// daemon reports it installed; any other state refuses the choice and keeps the
    /// previous selection. Each switch re-reads the daemon, and commits only while it is still
    /// the newest choice. Google Cloud is selectable only with a valid owner config.
    @MainActor
    func selectTranscriptionModel(
        _ choice: WiltedAutomationTranscriptionModel,
        managedAssets assetsOverride: WiltedManagedAssets? = nil,
        remembersLocalChoice: Bool = true
    ) async {
        if choice == .cloud {
            guard isCloudTranscriptionAvailable else { return }
            transcriptionSelectionGeneration &+= 1
            let generation = transcriptionSelectionGeneration
            if automationSettings.transcriptionModel != .cloud {
                updateAutomationSettings { $0.settingTranscriptionModel(.cloud) }
                await startDeferredPreparationsForCloud()
                // The owner may have gone back to On this Mac meanwhile.
                guard generation == transcriptionSelectionGeneration,
                      automationSettings.transcriptionModel.isCloud else { return }
                presentGoogleAIConsentIfNeeded()
            }
            return
        }
        let assets = assetsOverride ?? managedAssets
        // Taken before any suspension: the newest choice owns the selection.
        transcriptionSelectionGeneration &+= 1
        let generation = transcriptionSelectionGeneration
        let wasCloud = automationSettings.transcriptionModel.isCloud
        switch choice {
        case .parakeet:
            if remembersLocalChoice { rememberLocalTranscriptionModel(.parakeet) }
            if automationSettings.transcriptionModel != .parakeet {
                updateAutomationSettings { $0.settingTranscriptionModel(.parakeet) }
            }
        case .cohere2BQ4:
            // Every switch to Cohere reads the daemon itself; a cached "installed" is not
            // evidence, since the files may have been removed since the last check.
            // nil means a newer Check again superseded this read, so it authorizes nothing.
            let state = await assets.refreshCohereForSelection()
            guard generation == transcriptionSelectionGeneration, state == .installed else { return }
            if remembersLocalChoice { rememberLocalTranscriptionModel(.cohere2BQ4) }
            if automationSettings.transcriptionModel != .cohere2BQ4 {
                updateAutomationSettings { $0.settingTranscriptionModel(.cohere2BQ4) }
            }
        case .cloud:
            return
        }
        if wasCloud { await moveWaitingCloudStartsToThisMac() }
    }

    static let lastLocalTranscriptionModelPreferenceKey = "wilted.automation.lastLocalTranscriptionModel"

    /// The local model last selected, Parakeet when none is remembered.
    var lastLocalTranscriptionModel: WiltedAutomationTranscriptionModel {
        let stored = preferences.string(forKey: Self.lastLocalTranscriptionModelPreferenceKey)
            .flatMap(WiltedAutomationTranscriptionModel.init(rawValue:))
        return stored.flatMap { $0.isCloud ? nil : $0 } ?? .parakeet
    }

    private func rememberLocalTranscriptionModel(_ model: WiltedAutomationTranscriptionModel) {
        guard !model.isCloud else { return }
        preferences.set(model.rawValue, forKey: Self.lastLocalTranscriptionModelPreferenceKey)
    }

    /// Returns to On this Mac with the local model last chosen. Cohere is refused
    /// unless the daemon still reports it installed; then Parakeet is used, and that
    /// fallback never overwrites the remembered model, so a transient daemon read
    /// failure does not lose Cohere.
    @MainActor
    func selectOnThisMac(managedAssets assetsOverride: WiltedManagedAssets? = nil) async {
        let remembered = lastLocalTranscriptionModel
        await selectTranscriptionModel(remembered, managedAssets: assetsOverride)
        if automationSettings.transcriptionModel.isCloud {
            await selectTranscriptionModel(
                .parakeet, managedAssets: assetsOverride, remembersLocalChoice: false)
        }
    }

    /// Downloads Parakeet's files. Cohere has no in-app download.
    @MainActor
    func downloadParakeetModel(managedAssets assetsOverride: WiltedManagedAssets? = nil) async {
        await (assetsOverride ?? managedAssets).download(WiltedManagedAssets.parakeetID)
    }

    @MainActor
    func cancelParakeetModelDownload(managedAssets assetsOverride: WiltedManagedAssets? = nil) {
        (assetsOverride ?? managedAssets).cancel(WiltedManagedAssets.parakeetID)
    }
}

/// Google Cloud is the selected Transcription setting but its config is missing
/// or invalid when a run starts. The run fails closed before any spend
/// reservation and never transcribes locally instead.
struct WiltedCloudNotSetUp: Error, Equatable, LocalizedError, Sendable {
    /// Plain and bounded, so it is safe in the window record and on the row.
    static let reason = "Google Cloud is selected but not set up"

    var errorDescription: String? { Self.reason }
}
