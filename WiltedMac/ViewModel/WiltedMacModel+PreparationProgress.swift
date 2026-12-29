import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer

extension WiltedMacModel {
    /// Shows elapsed time only for the worker's exact per-pass heartbeat format.
    nonisolated static func loudnessPassLabel(_ stage: String, heartbeatDetail: String) -> String {
        guard let match = heartbeatDetail.wholeMatch(of: #/ffmpeg running for ([0-9]{1,6})s/#),
              let seconds = Int(match.output.1) else { return "\(stage)…" }
        let elapsed = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
        return "\(stage) · \(elapsed)…"
    }

    /// Reads the explicit step first. Older entries encode the step in their
    /// request key, optionally qualified by an attempt generation.
    nonisolated static func processorEvents(for run: PreparationRunSummary) -> [WiltedMacProcessorEvent] {
        run.entries.map { entry in
            WiltedMacProcessorEvent(
                id: entry.id, at: entry.status.emittedAt.date,
                stage: entry.status.step ?? legacyProcessorStep(for: entry),
                detail: entry.status.detail, fraction: entry.status.fraction
            )
        }
    }

    private nonisolated static func legacyProcessorStep(for entry: PreparationJournalEntry) -> String {
        let prefix = entry.requestID + "|"
        guard entry.id.hasPrefix(prefix) else { return entry.status.stage.rawValue }
        var key = entry.id.dropFirst(prefix.count)
        if let attempt = entry.status.attempt, key.hasPrefix(attempt.key + "|") {
            key = key.dropFirst(attempt.key.count + 1)
        }
        return key.split(separator: "#").first.map(String.init) ?? String(key)
    }

    /// Updates the active projection and its displayed row without reading the
    /// store. A newer journal row or terminal result keeps display precedence.
    func showPreparationStatus(
        _ progress: PodcastPreparationProgress, at emittedAt: Date,
        for episodeID: String, attempt: PreparationAttemptIdentity
    ) {
        observeCloudProgress(progress, for: episodeID)
        guard !isClosingTemporaryState, !Task.isCancelled, !progress.stage.hasPrefix("log."),
              podcastPreparationTasks[episodeID]?.isCancelled == false,
              isCurrentPreparationAttempt(attempt, for: episodeID),
              let projected = projectedProcessorRuns[episodeID],
              projected.outcome == .running, emittedAt >= projected.updatedAt else { return }
        let narrative = Self.preparationLabel(for: progress)
        let durableID = projected.id + "|" + attempt.key
        let index = processorRuns.firstIndex { $0 == projected || $0.id == durableID }
        let displayed = index.map { processorRuns[$0] } ?? projected
        guard displayed.outcome == .running, emittedAt >= displayed.updatedAt,
              narrative != displayed.narrative || progress.fraction != displayed.fraction else { return }

        let updated = WiltedMacProcessorRun(
            id: projected.id, itemID: projected.itemID, isPodcast: projected.isPodcast,
            title: projected.title, source: projected.source, stage: progress.stage,
            detail: progress.detail, narrative: narrative, fraction: progress.fraction, outcome: .running,
            updatedAt: emittedAt, events: displayed.events, timeline: displayed.timeline
        )
        projectedProcessorRuns[episodeID] = updated
        if let index {
            processorRuns[index] = updated
        } else {
            processorRuns.insert(updated, at: 0)
        }
    }
}
#endif

extension WiltedMacModel {
    /// Re-resolve the captured source at press time. An earlier rendered Retry
    /// cannot re-admit finished work or select another copy after refresh.
    func retryKeptPreparation(_ shown: WiltedMacEpisode) {
        guard let current = episodes.first(where: WiltedMacNavigationState.Receipt(shown).matches),
              backingEpisode(for: current)?.id == shown.id,
              current.downloadState == .completed, case .failed = current.preparationState,
              current.retiredAt == nil, current.removalKind == nil,
              !pendingFeedDecisionIDs.contains(current.id),
              !logicalMemberIDs(current.id).isDisjoint(with: podcastQueueIDs) else { return }
        prepareEpisode(current)
    }
}
