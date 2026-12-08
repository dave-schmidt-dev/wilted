import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedLibrary
import WiltedProducer

/// The speed picker's durable save, scoped to its own status line.
extension WiltedMacModel {
    /// Persists the chosen speed for the loaded episode. The live speed is
    /// already applied and is never rolled back; only the newest save may
    /// settle the status, and it never touches any other status line.
    func savePlaybackSpeed(_ speed: Double, for itemID: ItemID) {
        guard let store else { return }
        playbackCommands.speedOperation &+= 1
        let operation = playbackCommands.speedOperation
        playbackCommands.speedSave = WiltedMacSpeedSaveStatus(
            operation: operation, itemID: itemID.rawValue, speed: speed,
            phase: .saving, message: WiltedMacPlaybackCopy.speedSaving
        )
        let override = playbackCommands.speedSaveForTesting
        Task { [weak self] in
            defer { self?.playbackCommands.settledSpeedSaves += 1 }
            do {
                if let override {
                    try await override(speed)
                } else {
                    try await store.save(playbackSpeed: PodcastPlaybackSpeed(
                        itemID: itemID, speed: speed, updatedAt: Timestamp(Date())
                    ))
                }
                guard let self, self.playbackCommands.speedOperation == operation else { return }
                self.playbackCommands.speedSave = WiltedMacSpeedSaveStatus(
                    operation: operation, itemID: itemID.rawValue, speed: speed,
                    phase: .saved, message: WiltedMacPlaybackCopy.speedSaved
                )
            } catch {
                let stored = try? await store.playbackSpeed(for: itemID)
                guard let self, self.playbackCommands.speedOperation == operation else { return }
                let restart = stored?.speed ?? Double(self.playback?.defaultRate ?? 1)
                self.playbackCommands.speedSave = WiltedMacSpeedSaveStatus(
                    operation: operation, itemID: itemID.rawValue, speed: speed, phase: .failed,
                    message: WiltedMacPlaybackCopy.speedFailed(current: speed, restart: restart)
                )
            }
        }
    }

    /// The episode a speed choice is saved for. While a selection is opening,
    /// that is the incoming episode: its load keeps the choice (PB-7), so the
    /// outgoing one must not inherit it. Otherwise the loaded podcast episode.
    /// Articles keep no speed of their own.
    var speedSaveTarget: ItemID? {
        if let pending = playbackCommands.pending?.command, pending.kind == .select, let target = pending.itemID {
            guard !articles.contains(where: { $0.id == target }) else { return nil }
            return try? ItemID(rawValue: target)
        }
        guard isPodcastPlayback else { return nil }
        return playback?.itemID
    }

    /// The speed-save line for the loaded episode only.
    var currentSpeedSaveStatus: WiltedMacSpeedSaveStatus? {
        guard let status = playbackCommands.speedSave,
              status.itemID == playback?.itemID?.rawValue else { return nil }
        return status
    }

    func retrySpeedSave() {
        guard let status = currentSpeedSaveStatus, status.phase == .failed,
              let itemID = try? ItemID(rawValue: status.itemID) else { return }
        savePlaybackSpeed(playbackRate, for: itemID)
    }

    /// Stores the chosen rate as the Mac-authoritative fallback for the current show's new plays.
    func savePlaybackSpeedForCurrentShow(_ speed: Double) async {
        guard PlaybackSpeeds.contains(speed), isPodcastPlayback, let itemID = speedSaveTarget,
              let store, let episode = try? await store.podcastEpisode(for: itemID) else { return }
        let owner: String
        do {
            if let binding = try await store.libraryAccountBinding() {
                guard binding.state == .bound, libraryAccountStatus?.allowsSync == true,
                      let ownerToken = binding.ownerToken else { return }
                owner = ownerToken
            } else {
                owner = "local-library"
            }
            let fence = try await showSettingFence(owner: owner)
            let current = try await WiltedMacShowPlaybackSpeedStore(store: store).speeds(owner: owner)
            let value: LibraryShowPlaybackSpeed
            if let configured = current[episode.feedID.rawValue] {
                value = configured
            } else {
                value = try LibraryShowPlaybackSpeed(feedID: episode.feedID, speed: nil, revision: 0)
            }
            let result = try await WiltedMacShowPlaybackSpeedStore(store: store).apply(
                commandID: UUID().uuidString, owner: owner, feedID: episode.feedID,
                speed: speed, basedOnRevision: value.revision, fence: fence)
            if case .applied = result { librarySyncController?.requestPublish() }
        } catch {
            // The live rate already changed; a failed preference save does not undo playback.
        }
    }
}
#endif
