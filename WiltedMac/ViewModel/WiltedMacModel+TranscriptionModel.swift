import Foundation

extension WiltedMacModel {
    /// Selects the transcription model for future podcast preparations.
    ///
    /// Cohere 2B Q4 is installed outside Wilted. It is selectable only when the speech
    /// daemon reports it installed; any other state refuses the choice and keeps the
    /// previous selection. Each switch re-reads the daemon, and commits only while it is still
    /// the newest choice.
    @MainActor
    func selectTranscriptionModel(
        _ choice: WiltedAutomationTranscriptionModel,
        managedAssets assetsOverride: WiltedManagedAssets? = nil
    ) async {
        let assets = assetsOverride ?? managedAssets
        // Taken before any suspension: the newest choice owns the selection.
        transcriptionSelectionGeneration &+= 1
        let generation = transcriptionSelectionGeneration
        switch choice {
        case .parakeet:
            if automationSettings.transcriptionModel != .parakeet {
                updateAutomationSettings { $0.settingTranscriptionModel(.parakeet) }
            }
        case .cohere2BQ4:
            // Every switch to Cohere reads the daemon itself; a cached "installed" is not
            // evidence, since the files may have been removed since the last check.
            // nil means a newer Check again superseded this read, so it authorizes nothing.
            let state = await assets.refreshCohereForSelection()
            guard generation == transcriptionSelectionGeneration, state == .installed else { return }
            if automationSettings.transcriptionModel != .cohere2BQ4 {
                updateAutomationSettings { $0.settingTranscriptionModel(.cohere2BQ4) }
            }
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
