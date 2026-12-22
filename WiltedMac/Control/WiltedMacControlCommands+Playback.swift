import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

private enum WiltedMacControlPlaybackWait {
    case reached
    case waiting
    case failed(String)
}

extension WiltedMacControlCommands {
    func runPlay(episode query: String?) async -> WiltedMacControlResponse {
        if let query {
            let episode: WiltedMacEpisode
            switch lookupEpisode(query) {
            case let .failure(response): return response
            case let .episode(value): episode = value
            }
            guard model.canPlayEpisode(episode) else {
                return .error(
                    .badRequest,
                    "\(episode.title) is not ready to play. Download and prepare it first."
                )
            }
            let title = episode.title
            let beforeGeneration = model.playbackCommands.generation
            model.playLarderEpisode(episode)
            let accepted = model.playbackCommands.generation > beforeGeneration
                || model.playbackCommands.pending?.command.itemID == episode.id
            guard accepted else {
                return .error(
                    .failed,
                    model.playbackError ?? model.playbackCommands.failure?.message
                        ?? "Could not play \(title)."
                )
            }
            let outcome = await waitForPlayback {
                // While the selection is pending, the audio still running may be the old item's.
                if model.playbackCommands.pending == nil,
                   self.isPlaying(episodeID: episode.id) { return .reached }
                if let failure = model.playbackCommands.failure,
                   failure.itemID == nil || failure.itemID == episode.id {
                    return .failed(failure.message)
                }
                if model.playbackCommands.pending == nil {
                    if let error = model.playbackError, !error.isEmpty {
                        return .failed(error)
                    }
                    return .failed("\(title) did not start playing.")
                }
                return .waiting
            }
            return playbackResponse(outcome, reached: "Playing \(title).", still: "\(title) is still starting.")
        }

        guard model.hasCurrentPlayback, model.playback != nil else {
            return .error(.badRequest, "Nothing is loaded to play.")
        }
        let title = loadedTitle()
        if isLoadedPlaying() {
            return .ok("Playing \(title).")
        }
        let beforeGeneration = model.playbackCommands.generation
        let hadPending = model.playbackCommands.pending != nil
        model.startPlayback()
        if !hadPending, model.playbackCommands.pending == nil,
           model.playbackCommands.generation == beforeGeneration, !isLoadedPlaying() {
            return .error(
                .failed,
                model.playbackError ?? model.playbackCommands.failure?.message
                    ?? "Could not resume \(title)."
            )
        }
        let outcome = await waitForPlayback {
            if self.isLoadedPlaying() { return .reached }
            if let failure = model.playbackCommands.failure {
                return .failed(failure.message)
            }
            if model.playbackCommands.pending == nil {
                if let error = model.playbackError, !error.isEmpty {
                    return .failed(error)
                }
                return .failed("\(title) did not start playing.")
            }
            return .waiting
        }
        return playbackResponse(outcome, reached: "Playing \(title).", still: "\(title) is still starting.")
    }

    func runPause() async -> WiltedMacControlResponse {
        guard model.hasCurrentPlayback, model.playback != nil else {
            return .error(.badRequest, "Nothing is loaded.")
        }
        let title = loadedTitle()
        model.pausePlayback()
        let outcome = await waitForPlayback {
            if !self.isLoadedPlaying(),
               model.playbackCommands.pending?.command.kind.startsAudio != true {
                return .reached
            }
            if let failure = model.playbackCommands.failure, failure.itemID == nil {
                return .failed(failure.message)
            }
            return .waiting
        }
        switch outcome {
        case .reached:
            return .ok("Paused \(title).")
        case let .failed(message):
            return .error(.failed, message)
        case .waiting:
            return .error(.failed, "Still pausing \(title).")
        }
    }

    func runRewind() async -> WiltedMacControlResponse {
        await seekBy(-WiltedMacModel.backwardSkipSeconds, message: "Rewound 15 seconds.")
    }

    func runForward() async -> WiltedMacControlResponse {
        await seekBy(WiltedMacModel.forwardSkipSeconds, message: "Skipped forward 30 seconds.")
    }

    private func seekBy(_ seconds: TimeInterval, message: String) async -> WiltedMacControlResponse {
        guard model.hasCurrentPlayback, model.playback != nil else {
            return .error(.badRequest, "Nothing is loaded.")
        }
        let beforeGeneration = model.playbackCommands.generation
        if seconds < 0 {
            model.rewind()
        } else {
            model.forward()
        }
        guard model.playbackCommands.generation > beforeGeneration else {
            return .error(.failed, model.playbackError ?? "Could not move the playhead.")
        }
        return .ok(message)
    }

    func runNext() async -> WiltedMacControlResponse {
        await stepEpisode(previous: false)
    }

    func runPrevious() async -> WiltedMacControlResponse {
        await stepEpisode(previous: true)
    }

    private func stepEpisode(previous: Bool) async -> WiltedMacControlResponse {
        guard model.hasCurrentPlayback, model.playback != nil else {
            return .error(.badRequest, "Nothing is loaded.")
        }
        let canStep = previous ? model.canSelectPreviousEpisode : model.canSelectNextEpisode
        guard canStep else {
            return .error(
                .badRequest,
                previous ? "There is no previous episode." : "There is no next episode."
            )
        }
        let beforeGeneration = model.playbackCommands.generation
        let beforeEpisodeID = model.currentPodcastEpisodeID
        let beforePending = model.playbackCommands.pending?.command.token
        if previous {
            model.previousPlayback()
        } else {
            model.nextPlayback()
        }
        let accepted = model.playbackCommands.generation > beforeGeneration
            || model.currentPodcastEpisodeID != beforeEpisodeID
            || model.playbackCommands.pending?.command.token != beforePending
        guard accepted else {
            return .error(.failed, previous ? "Could not open the previous episode." : "Could not open the next episode.")
        }
        return .ok(previous ? "Opening previous episode." : "Opening next episode.")
    }

    func runSeek(seconds: Double) async -> WiltedMacControlResponse {
        guard model.hasCurrentPlayback, model.playback != nil else {
            return .error(.badRequest, "Nothing is loaded.")
        }
        let title = loadedTitle()
        let duration = model.playback?.durationSeconds ?? model.playbackDurationSeconds
        guard duration.isFinite, duration >= 0, seconds <= duration else {
            let maximum = max(0, duration.isFinite ? duration : 0)
            return .error(
                .badRequest,
                "Seek position \(formatted(seconds)) is past the duration of \(title) "
                    + "(\(formatted(maximum)) seconds)."
            )
        }
        let beforeGeneration = model.playbackCommands.generation
        model.scrub(to: seconds)
        guard model.playbackCommands.generation > beforeGeneration else {
            return .error(.failed, model.playbackError ?? "Could not seek in \(title).")
        }
        return .ok("Seeking to \(formatted(seconds)) seconds.")
    }

    private func waitForPlayback(
        _ condition: @MainActor () -> WiltedMacControlPlaybackWait
    ) async -> WiltedMacControlPlaybackWait {
        let first = condition()
        switch first {
        case .waiting: break
        default: return first
        }
        let timeout = playbackWaitTimeout
        guard timeout > 0 else { return .waiting }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 20_000_000)
            let outcome = condition()
            switch outcome {
            case .waiting: continue
            default: return outcome
            }
        }
        return condition()
    }

    private func playbackResponse(
        _ outcome: WiltedMacControlPlaybackWait,
        reached: String,
        still: String
    ) -> WiltedMacControlResponse {
        switch outcome {
        case .reached: return .ok(reached)
        case let .failed(message): return .error(.failed, message)
        case .waiting: return .ok(still)
        }
    }

    private func isPlaying(episodeID: String) -> Bool {
        guard isLoadedPlaying() else { return false }
        return model.currentPodcastEpisodeID == episodeID
            || model.playback?.itemID?.rawValue == episodeID
    }

    private func isLoadedPlaying() -> Bool {
        model.playback?.liveIsPlaying == true || model.isPlaying
    }

    private func loadedTitle() -> String {
        model.currentEpisode?.title ?? model.currentArticle?.title ?? "the loaded item"
    }

    private func formatted(_ value: TimeInterval) -> String {
        if value.rounded() == value { return String(Int(value)) }
        return String(format: "%.2f", value)
            .replacingOccurrences(of: "0+$", with: "", options: [.regularExpression])
            .replacingOccurrences(of: "\\.$", with: "", options: [.regularExpression])
    }
}
#endif
