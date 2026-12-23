import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

extension WiltedMacControlCommands {
    func runStatus() async -> WiltedMacControlResponse {
        let status = currentStatus()
        let message = status.loaded.map { "Loaded \($0.title)." } ?? "Nothing loaded."
        return .ok(message, status: status)
    }

    private func currentStatus() -> WiltedMacControlStatus {
        var preparing: [WiltedMacControlPreparingEpisode] = []
        let waitingIDs = model.preparationQueue.itemIDs
        for episode in model.episodes {
            if let row = model.prepareAgainRows[episode.id], row.isRunning {
                if case .waiting = row.phase { continue }
                preparing.append(WiltedMacControlPreparingEpisode(
                    id: episode.id, title: episode.title, stage: row.label
                ))
            } else if case let .preparing(stage) = episode.preparationState,
                      !waitingIDs.contains(episode.id),
                      !model.isDeferredForOffPeak(episode.id),
                      stage != WiltedMacModel.preparationQueuedStage {
                preparing.append(WiltedMacControlPreparingEpisode(
                    id: episode.id, title: episode.title, stage: activeStage(for: episode, fallback: stage)
                ))
            }
        }

        let waiting = model.preparationQueue.entries
        let downloads = model.episodes
            .filter { $0.downloadState.isInFlight }
            .map { WiltedMacControlDownload(id: $0.id, title: $0.title) }
        let refreshRunning = model.podcastRefreshTask != nil
            || model.isRefreshingPodcasts
            || model.automaticFeedRefreshInFlight

        return WiltedMacControlStatus(
            loaded: loadedStatus(),
            preparing: preparing,
            waiting: WiltedMacControlWaitingPreparations(
                count: waiting.count, titles: waiting.map(\.title)
            ),
            downloads: downloads,
            refreshRunning: refreshRunning
        )
    }

    private func loadedStatus() -> WiltedMacControlLoadedItem? {
        let playing = model.playback?.liveIsPlaying ?? model.isPlaying
        if let episode = model.currentEpisode {
            return WiltedMacControlLoadedItem(
                id: episode.id, title: episode.title, feed: episode.feedTitle,
                positionSeconds: model.playbackPositionSeconds,
                durationSeconds: model.playbackDurationSeconds,
                playing: playing
            )
        }
        if let article = model.currentArticle {
            return WiltedMacControlLoadedItem(
                id: article.id, title: article.title, feed: article.source,
                positionSeconds: model.playbackPositionSeconds,
                durationSeconds: model.playbackDurationSeconds,
                playing: playing
            )
        }
        return nil
    }

    private func activeStage(for episode: WiltedMacEpisode, fallback: String) -> String {
        if WiltedCloudPrepareStageText.allRowStages.contains(fallback)
            || model.hasActiveCloudPreparation(episode.id) {
            return fallback
        }
        guard let run = model.processorRuns.first(where: { $0.itemID == episode.id && $0.outcome == .running }),
              !run.narrative.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallback
        }
        return run.narrative.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif
