import SwiftUI

/// Work and Keep receipts share one status and action. Busy progress is
/// measured only for the current transfer or preparation attempt.
struct WiltedMacWorkRow: View {
    @Bindable var model: WiltedMacModel
    let episode: WiltedMacEpisode
    var receipt: WiltedMacNavigationState.Receipt?
    var parent: WiltedMacLarderView?
    @Environment(\.colorScheme) private var scheme

    /// Larder shows the representative's title, but its work belongs to the
    /// projected raw source. A Keep receipt is always pinned to its own copy.
    var actionTarget: WiltedMacEpisode {
        receipt == nil ? model.backingEpisode(for: episode) ?? episode : episode
    }

    private func stillCurrent(_ captured: WiltedMacEpisode) -> Bool {
        guard let backing = model.backingEpisode(for: episode) else { return false }
        return WiltedMacNavigationState.Receipt(captured).matches(backing) && (receipt?.matches(backing) ?? true)
    }

    func retry(_ captured: WiltedMacEpisode) {
        guard stillCurrent(captured) else { return }
        model.retryKeptPreparation(captured)
    }

    var body: some View {
        let target = actionTarget
        let larder = parent ?? WiltedMacLarderView(model: model, paneMode: .bottom)
        let group = WiltedMacModel.larderGroup(for: target)
        let linked = receipt.flatMap { ref in
            model.backingEpisode(for: episode).flatMap { $0.id == ref.episodeID ? nil : $0 }
        }
        let inFlight = linked == nil && larder.isActiveEpisode(target)
        let failure = linked == nil && target.lifecyclePresentation.isFailure
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            HStack(spacing: WiltedTheme.Spacing.small) {
                WiltedMacEpisodeArtwork(episode: episode, size: 40)
                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                    WiltedMacThreeLineNotesTitle(episode: episode,
                        source: model.episodeInfoSource(id: episode.id, showTitle: episode.feedTitle))
                    Text(episode.feedTitle).wiltedFont(.utility).lineLimit(1)
                    Text(linked == nil ? status(larder) : "Linked episode").wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(failure ? .error : .secondaryText, scheme: scheme))
                        .fixedSize(horizontal: false, vertical: true)
                    if linked == nil, let note = larder.cloudQuitNote(for: target) {
                        Text(note).wiltedFont(.utility)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: WiltedTheme.Spacing.xSmall) {
                    if let receipt, let source = linked {
                        let current = model.isPodcastPlayback && model.currentPodcastEpisodeID == source.id
                        Button(current ? "Show player" : "In Larder") { model.showLinkedKept(receipt) }
                            .help("Show the linked episode without changing playback")
                            .accessibilityIdentifier("wilted-kept-linked-\(episode.id)")
                    } else if group == .playable, let receipt {
                        let pending = model.playbackCommands.pending?.command.itemID == episode.id
                        Button(pending ? "Opening…" : "Play") { model.playKept(receipt) }
                            .buttonStyle(.borderedProminent)
                            .disabled(pending || episode.isPlayed || !model.canPlayEpisode(episode))
                    } else if inFlight {
                        Button("Cancel") {
                            guard stillCurrent(target) else { return }
                            if target.downloadState.isInFlight { model.cancelEpisodeDownload(target) }
                            else { model.cancelEpisodePreparation(target) }
                        }
                        .accessibilityLabel("Cancel work on \(episode.title)")
                    } else if target.downloadState == .completed, case .failed = target.preparationState {
                        Button("Retry") { retry(target) }
                            .help("Retry preparation using this download")
                            .accessibilityLabel("Retry preparing \(episode.title)")
                    } else {
                        larder.nextStepControl(target, group: group)
                    }
                    if failure {
                        Menu("More") { managementActions }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .accessibilityLabel("More actions for \(episode.title)")
                            .accessibilityIdentifier("wilted-work-more-\(episode.id)")
                    }
                }
                .frame(minWidth: 64)
            }
            if inFlight {
                if let fraction { ProgressView(value: fraction).accessibilityLabel("Progress") }
                else { WiltedLoadingMotif(size: .compact, label: "Working") }
            }
        }
        .contextMenu { if linked == nil { managementActions } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-work-row-\(episode.id)")
    }

    @ViewBuilder var managementActions: some View {
        let target = actionTarget
        if model.hasStartedEpisode(target) && !target.isPlayed {
            Button("Mark completed") { if stillCurrent(target) { model.skipEpisode(target) } }
                .accessibilityIdentifier("wilted-work-complete-\(episode.id)")
        }
        if let parent {
            parent.episodeActions(target)
        } else {
            WiltedMacAddToPlaylistMenu(model: model, entryID: target.id)
            if model.canShowInFinder(target) {
                Button("Show in Finder") { model.showInFinder(target) }
            }
        }
        if canReplaceDownload(target) {
            Button("Download again") {
                guard let current = model.episodes.first(where: WiltedMacNavigationState.Receipt(target).matches),
                      canReplaceDownload(current) else { return }
                model.redownloadEpisode(current)
            }
            .help("Replace the downloaded file. This show’s preparation settings still apply.")
        }
        Divider()
        Button("Remove from Larder", role: .destructive) { removeFromLarder(target) }
            .accessibilityIdentifier("wilted-work-remove-\(episode.id)")
    }

    func removeFromLarder(_ captured: WiltedMacEpisode? = nil) {
        let target = captured ?? actionTarget
        guard stillCurrent(target) else { return }
        model.removeEpisodeFromUpNext(target.id)
    }

    /// Replacing audio is a separate, explicit recovery action. Retry keeps it.
    func canReplaceDownload(_ item: WiltedMacEpisode) -> Bool {
        guard item.downloadState == .completed, case .failed = item.preparationState,
              !item.isAudiobook, item.feedID != nil, item.enclosureURL != nil,
              item.removalKind == nil, item.retiredAt == nil, !model.isCloudLarderEpisode(item.id),
              model.currentPodcastEpisodeID != item.id, stillCurrent(item), model.backingEpisode(for: item)?.id == item.id,
              !model.hasActiveCloudPreparation(item.id), model.podcastPreparationTasks[item.id] == nil,
              model.podcastQueueIDs.contains(item.id) else { return false }
        return true
    }

    func status(_ larder: WiltedMacLarderView) -> String {
        let target = actionTarget
        if !target.downloadState.isInFlight,
           let cause = larder.preparationFailureCause(target, group: WiltedMacModel.larderGroup(for: target)) {
            return target.downloadState == .completed ? "\(cause) · Download kept" : cause
        }
        if model.isDeferredForOffPeak(target.id) { return larder.deferredPresentation(for: target).statusLine }
        if larder.isActiveEpisode(target) { return larder.activeStatusLabel(for: target) }
        return target.lifecyclePresentation.label
    }

    private var fraction: Double? {
        let target = actionTarget
        if case .downloading(let bytes, let total) = target.downloadState, let total, total > 0 {
            return min(1, max(0, Double(bytes) / Double(total)))
        }
        guard target.preparationState.isRunning else { return nil }
        return model.preparationFraction(forEpisode: target.id)
    }
}
