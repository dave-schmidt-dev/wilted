import Foundation
import OSLog

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

extension WiltedMacModel {
    func configurePlaybackStateHandlers() {
        playback?.podcastStateHandler = { [weak self] itemID, fault in
            self?.applyPodcastPlaybackObservation(itemID: itemID, fault: fault)
        }
        playback?.transportFailureHandler = { [weak self] error in
            self?.recordInterruptionResumeFailure(error)
        }
    }

    func markAudioRouteRecoveryFailed(itemID: String?) {
        self.audioRouteFault = true
        isPlaying = playback?.liveIsPlaying ?? false
        playbackError = WiltedMacPlaybackCopy.routeFailed
        playbackCommands.failure = WiltedMacPlaybackFailure(
            kind: .routeFault, itemID: itemID, message: WiltedMacPlaybackCopy.routeFailed
        )
        refreshPlaybackReadout()
        Self.playbackLog.error("Playback start failed: cause=unsafe-route")
    }

    func recordPlaybackRefusal(itemID: String?) {
        audioRouteFault = false
        isPlaying = playback?.liveIsPlaying ?? false
        let failure = WiltedMacPlaybackFailure(
            kind: .refused, itemID: itemID, message: WiltedMacPlaybackCopy.refused
        )
        playbackCommands.failure = failure
        playbackError = failure.message
        refreshPlaybackReadout()
        Self.playbackLog.error("Playback start failed: cause=backend-refused")
    }

    func recordPlaybackDecodeFailure(itemID: String?) {
        audioRouteFault = false
        isPlaying = playback?.liveIsPlaying ?? false
        let failure = WiltedMacPlaybackFailure(
            kind: .unreadable, itemID: itemID, message: WiltedMacPlaybackCopy.unreadable
        )
        playbackCommands.failure = failure
        playbackError = failure.message
        refreshPlaybackReadout()
        Self.playbackLog.error("Playback start failed: cause=media-decode-failed")
    }

    func recordInterruptionResumeFailure(_ error: PlaybackTransportError) {
        guard playbackCommands.pending == nil else { return }
        refreshPlaybackReadout()
        switch error {
        case .backendRefused(let id):
            recordPlaybackRefusal(itemID: id.rawValue)
        case .routeUnavailable:
            markAudioRouteRecoveryFailed(itemID: playback?.itemID?.rawValue)
        case .decodeFailed(let id):
            recordPlaybackDecodeFailure(itemID: id.rawValue)
        }
        enqueuePlaybackCheckpoint()
    }

    /// A new item, revision or session earns a fresh automatic recovery.
    func refreshAudioRouteRecoveryBudget() {
        guard let playback, let itemID = playback.itemID, let revisionID = playback.revisionID else { return }
        let scope = WiltedMacPlaybackRecoveryScope(
            itemID: itemID.rawValue, revisionID: revisionID.rawValue, sessionID: playback.sessionID ?? ""
        )
        guard playbackCommands.recoveryScope != scope else { return }
        playbackCommands.recoveryScope = scope
        audioRouteRecoveryAttempted = false
    }

    // MARK: Failures

    /// Classifies a failure for the newest command only. Missing or unready
    /// media never touches the route budget; only a typed route fault does.
    func recordPlaybackCommandFailure(
        _ error: Error, for command: WiltedMacPlaybackCommand, fallback: String
    ) async {
        guard playbackCommands.generation == command.token else { return }
        if let playback { isPlaying = playback.liveIsPlaying }
        refreshPlaybackReadout()
        // A rule is holding this file while it decides whether to remove it.
        // The listener can retry after that short operation settles. Do not
        // turn the temporary refusal into a missing-audio command failure.
        if case PlaybackControllerError.mediaDeletionInProgress = error { return }
        let failure: WiltedMacPlaybackFailure
        switch error {
        case PlaybackTransportError.backendRefused(let id):
            failure = .init(kind: .refused, itemID: id.rawValue, message: WiltedMacPlaybackCopy.refused)
            Self.playbackLog.error("Playback start failed: cause=backend-refused")
        case PlaybackTransportError.routeUnavailable:
            Self.playbackLog.error("Playback start failed: cause=unsafe-route")
            await recoverRouteForCommand(command)
            return
        case PlaybackTransportError.decodeFailed(let id):
            failure = .init(kind: .unreadable, itemID: id.rawValue, message: WiltedMacPlaybackCopy.unreadable)
            Self.playbackLog.error("Playback start failed: cause=media-decode-failed")
        case PlaybackControllerError.podcastMediaUnavailable(let id):
            let episodeIndex = episodes.firstIndex { $0.id == id.rawValue }
            let notReady = episodeIndex.map {
                episodes[$0].downloadState != .completed || !episodes[$0].preparationState.isPrepared
            } ?? false
            if let episodeIndex { episodes[episodeIndex].isReadyMediaAvailable = false }
            failure = .init(kind: notReady ? .notReady : .missingMedia, itemID: id.rawValue,
                            message: notReady ? WiltedMacPlaybackCopy.notReady : WiltedMacPlaybackCopy.missing)
        case PlaybackControllerError.podcastMediaUnreadable(let id):
            failure = .init(kind: .unreadable, itemID: id.rawValue, message: WiltedMacPlaybackCopy.unreadable)
            Self.playbackLog.error("Playback start failed: cause=media-decode-failed")
        default:
            failure = .init(kind: .unavailable, itemID: command.itemID, message: fallback)
        }
        playbackCommands.failure = failure
        playbackError = failure.message
    }

    /// A typed route fault inside a command spends the scope's one automatic
    /// recovery, then resumes the command's start if it had one.
    func recoverRouteForCommand(_ command: WiltedMacPlaybackCommand) async {
        refreshAudioRouteRecoveryBudget()
        guard let playback, !audioRouteRecoveryAttempted else {
            markAudioRouteRecoveryFailed(itemID: command.itemID)
            return
        }
        audioRouteRecoveryAttempted = true
        playbackCommands.pending = WiltedMacPlaybackPending(command: command, message: WiltedMacPlaybackCopy.routeRetrying)
        defer { enqueuePlaybackCheckpoint() }
        do {
            try await playback.recoverFromRouteChange()
            guard isCurrentPlaybackCommand(command) else { return }
            if command.kind.startsAudio { _ = try playback.start() }
            audioRouteFault = false
            playbackError = nil
            isPlaying = playback.isPlaying
            refreshPlaybackReadout()
        } catch {
            guard playbackCommands.generation == command.token else { return }
            isPlaying = playback.liveIsPlaying
            if case PlaybackTransportError.backendRefused = error {
                recordPlaybackRefusal(itemID: command.itemID)
                return
            }
            if case PlaybackTransportError.decodeFailed(let id) = error {
                recordPlaybackDecodeFailure(itemID: id.rawValue)
                return
            }
            markAudioRouteRecoveryFailed(itemID: command.itemID)
        }
    }
}
#endif
