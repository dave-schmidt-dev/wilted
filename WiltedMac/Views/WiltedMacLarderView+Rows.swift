import AppKit
import SwiftUI
import WiltedDomain

extension WiltedMacLarderView {
    @ViewBuilder
    func showSettingsAction(feedID: String?) -> some View {
        if let feedID, model.subscriptions.contains(where: { $0.id == feedID }) {
            Button("Show settings") { presentShowSettings(for: feedID) }
                .accessibilityIdentifier("wilted-larder-show-settings-\(feedID)")
        }
    }

    func larderRow(
        _ episode: WiltedMacEpisode,
        position: Int,
        count: Int,
        showsGroupName: Bool,
        nextLabel: String? = nil
    ) -> some View {
        WiltedMacLarderRowContent(larder: self, episode: episode, position: position, count: count, showsGroupName: showsGroupName, nextLabel: nextLabel)
    }

    func rowContent(_ episode: WiltedMacEpisode, position: Int, count: Int, showsGroupName: Bool, nextLabel: String?, scheme colorScheme: ColorScheme) -> some View {
        let group = WiltedMacModel.larderGroup(for: episode)
        return VStack(spacing: 0) {
            Rectangle()
                .fill(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                .frame(height: 2)
                .opacity(dropTargetID == episode.id ? 1 : 0)
                .accessibilityHidden(true)
            HStack(spacing: WiltedTheme.Spacing.small) {
            Text(String(format: "%02d", position))
                .wiltedFont(.utility)
                .monospacedDigit()
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .accessibilityHidden(true)
            rowArtwork(episode)
            VStack(alignment: .leading, spacing: 2) {
                WiltedMacThreeLineNotesTitle(
                    episode: episode,
                    source: model.episodeInfoSource(id: episode.id, showTitle: episode.feedTitle)
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isActiveEpisode(episode) {
                    Text(activeStatusLabel(for: episode))
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-larder-active-status-\(episode.id)")
                    if let quitNote = cloudQuitNote(for: episode) {
                        Text(quitNote)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("wilted-larder-can-quit-\(episode.id)")
                    }
                    WiltedMacEpisodeMetadata(
                        episode: episode, identifier: "wilted-larder-metadata-\(episode.id)", isLarder: true
                    )
                } else {
                    HStack(spacing: 0) {
                        Text(episode.presentation.showLabel).lineLimit(1)
                        Text(" - \(WiltedMacEpisodePresentation.durationLabel(episode.presentation.sourceDurationSeconds))")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-larder-metadata-\(episode.id)")
                    // Listening progress shares the date line so publication
                    // and listening state stay together.
                    HStack(spacing: WiltedTheme.Spacing.small) {
                        Text(episode.presentation.publicationLabel)
                            .lineLimit(1)
                            .accessibilityIdentifier("wilted-larder-date-\(episode.id)")
                        if let fraction = WiltedMacListeningProgress.fraction(for: episode),
                           let remaining = WiltedMacListeningProgress.remainingLabel(for: episode) {
                            HStack(spacing: WiltedTheme.Spacing.small) {
                                ProgressView(value: fraction)
                                    .tint(WiltedTheme.color(.progress, scheme: colorScheme))
                                    .frame(width: 60)
                                Text(remaining).lineLimit(1)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Listened \(Int((fraction * 100).rounded())) percent, \(remaining)")
                            .accessibilityIdentifier("wilted-larder-listening-\(episode.id)")
                        }
                    }
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    // Without local audio the row has room here for the whole sentence.
                    if group == .available, !episode.downloadState.isInFlight,
                       let cause = preparationFailureCause(episode, group: group) {
                        Text(cause)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("wilted-larder-preparation-cause-\(episode.id)")
                    }
                    if let again = model.prepareAgainRows[episode.id] {
                        prepareAgainStatus(episode, again, scheme: colorScheme)
                    }
                    if let startupWait = model.startupRetryHelp(for: episode.id) {
                        Text(WiltedMacModel.startupRetryStage)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                            .help(startupWait)
                    } else if model.isDeferredForOffPeak(episode.id) {
                        // The button says what it does; this line says the state and where.
                        Text(deferredPresentation(for: episode).statusLine)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                            .lineLimit(1)
                            .accessibilityIdentifier("wilted-larder-queued-location-\(episode.id)")
                    }
                }
                WiltedMacSavedTimeLine(
                    text: episode.preparationStamp?.timeSavedSummary,
                    identifier: "wilted-larder-time-saved-\(episode.id)",
                    compact: true
                )
                // Shown whatever the row is doing, so a flagged episode that is already
                // downloading or preparing still offers its two answers.
                if let earlier = episode.possibleDuplicateOf {
                    WiltedMacPossibleDuplicateNotice(model: model, episode: episode, earlierTitle: earlier)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let nextLabel {
                Text(nextLabel)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                    .fixedSize()
                    .accessibilityIdentifier("wilted-queue-next")
            }
            // `circle.grid.2x3.fill` is not in the system symbol set -- the
            // handle drew as a blank square on every Larder row, so the reorder
            // affordance was invisible. Checked against NSImage before
            // choosing the replacement rather than swapping one guess for
            // another.
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
                .draggable(episode.id)
                .help("Drag to reorder")
                .accessibilityLabel("Reorder \(episode.title)")
                .accessibilityAction(named: Text("Move earlier")) {
                    model.moveVisibleQueueRow(episode.id, by: -1)
                }
                .accessibilityAction(named: Text("Move later")) {
                    model.moveVisibleQueueRow(episode.id, by: 1)
                }
            if group == .downloaded, let cause = preparationFailureCause(episode, group: group) {
                Text(cause)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .lineLimit(5)
                    .frame(maxWidth: 220, alignment: .trailing)
                    .help(cause)
                    .accessibilityIdentifier("wilted-larder-preparation-cause-\(episode.id)")
            }
            nextStepControl(episode, group: group)
                .controlSize(.small)
            // Visible, not only in the context menu: a row can reach the
            // reader's playlists without discovering a right-click.
            WiltedMacAddToPlaylistMenu(model: model, entryID: episode.id, style: .rowAction)
            // Manual completion declares finished without inventing listening time.
            let canMarkCompleted = model.hasStartedEpisode(episode) && !episode.isPlayed
            HStack(spacing: 2) {
                if canMarkCompleted {
                    Button { model.skipEpisode(episode) } label: {
                        Label("Mark completed", systemImage: "checkmark")
                    }
                        .labelStyle(.iconOnly)
                        .help("Mark completed")
                        .accessibilityLabel("Mark \(episode.title) completed")
                        .accessibilityIdentifier("wilted-larder-mark-completed-\(episode.id)")
                } else {
                    Color.clear
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                }
                // Keep Remove in its existing trailing slot when the completion
                // control is hidden.
                Button { model.removeEpisodeFromUpNext(episode.id) } label: {
                    Label("Remove from Larder", systemImage: "minus.circle")
                }
                    .labelStyle(.iconOnly)
                    .help("Remove from Larder")
                    .accessibilityLabel("Remove \(episode.title) from Larder")
                    .accessibilityIdentifier("wilted-larder-remove-\(episode.id)")
            }
            .controlSize(.small)
            .frame(width: Self.trailingActionSlotsWidth, alignment: .trailing)
            }
        }
        .padding(.vertical, WiltedTheme.Spacing.small)
        .dropDestination(for: String.self) { draggedIDs, _ in
            model.dropVisibleQueueRows(draggedIDs, before: episode.id)
        } isTargeted: { targeted in
            dropTargetID = targeted ? episode.id : nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(episode.title), number \(position) in Larder")
        .accessibilityValue("\(position) of \(count)")
        .accessibilityIdentifier("wilted-larder-row-\(episode.id)")
        .contextMenu { episodeActions(episode) }
    }

    @ViewBuilder func episodeActions(_ episode: WiltedMacEpisode) -> some View {
        WiltedMacAddToPlaylistMenu(model: model, entryID: episode.id)
        showSettingsAction(feedID: episode.feedID)
        if model.canShowInFinder(episode) {
            Button("Show in Finder") { model.showInFinder(episode) }
                .accessibilityIdentifier("wilted-larder-show-in-finder-\(episode.id)")
        }
        if model.canPrepareAgain(episode) {
            Divider()
            Button(model.prepareAgainMenuTitle(for: episode)) { model.prepareAgain(episode) }
                .accessibilityIdentifier("wilted-larder-prepare-again-\(episode.id)")
        }
        // Only for a link an earlier version made; Wilted no longer links episodes.
        if model.linkedEpisodeAssociation(for: episode) != nil {
            Divider()
            Button("Unlink Episodes\u{2026}") {
                Task { unlinkReview = await model.prepareLinkedEpisodeUnlink(for: episode) }
            }
            .accessibilityIdentifier("wilted-larder-unlink-\(episode.id)")
        }
    }

    /// Whether an episode has in-flight work and is presented in the Active Work section.
    func isActiveEpisode(_ episode: WiltedMacEpisode) -> Bool {
        episode.downloadState.isInFlight || (episode.preparationState.isRunning && !model.isDeferredForOffPeak(episode.id))
    }

    /// The live narrative status shown in place of idle metadata while work is in flight.
    func activeStatusLabel(for episode: WiltedMacEpisode) -> String {
        if !episode.downloadState.isInFlight, case .preparing(let stage) = episode.preparationState {
            if stage == WiltedMacModel.preparationQueuedStage { return queuedLabel }
            if stage == WiltedMacModel.cloudLimitTakeoverStage { return stage }
            if WiltedCloudPrepareStageText.allRowStages.contains(stage) { return stage }
        }
        let lifecycle = episode.lifecyclePresentation.primaryLabel
        if let run = model.processorRuns.first(where: { $0.itemID == episode.id && $0.outcome == .running }),
           !run.narrative.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let narrative = run.narrative.trimmingCharacters(in: .whitespacesAndNewlines)
            if narrative == WiltedMacModel.speechWaitLabel { return narrative }
            if narrative.caseInsensitiveCompare(lifecycle) == .orderedSame || narrative.lowercased().hasPrefix(lifecycle.lowercased()) {
                return narrative
            }
            if lifecycle.isEmpty {
                return narrative
            }
            return "\(lifecycle) · \(narrative)"
        }
        return episode.lifecyclePresentation.label
    }

    /// Second short text shown while Google owns the run, hidden while collecting or saving.
    func cloudQuitNote(for episode: WiltedMacEpisode) -> String? {
        guard !episode.downloadState.isInFlight,
              case .preparing(let stage) = episode.preparationState,
              WiltedCloudPrepareStageText.workingOnGoogleStages.contains(stage) else { return nil }
        return WiltedCloudPrepareStageText.canQuitNote
    }

    /// Whether a kept, idle, undownloaded episode shows Prepare under Google Cloud.
    func showsCloudPrepareButton(for episode: WiltedMacEpisode) -> Bool {
        guard model.automationSettings.transcriptionModel.isCloud,
              model.preparesWithoutLocalAudio(episode) else { return false }
        if let feedID = episode.feedID {
            return feedPolicyBoard.resolved(for: feedID).autoPrepare
        }
        return model.automationSettings.feedAutomationDefaults.autoPrepare
    }

    /// The show's artwork at row size, or the produce tile when the feed
    /// published none or it has not arrived. A report has its own tile: it has no show.
    @ViewBuilder private func rowArtwork(_ episode: WiltedMacEpisode) -> some View {
        WiltedMacEpisodeArtwork(episode: episode, size: 40)
    }

    /// A prepare-again run's line under a Ready row: the live stage with its
    /// transfer progress, or the note a run that changed nothing leaves.
    private func prepareAgainStatus(
        _ episode: WiltedMacEpisode, _ row: WiltedMacPrepareAgainRow, scheme colorScheme: ColorScheme
    ) -> some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
            if row.isRunning {
                if let fraction = row.fraction {
                    ProgressView(value: fraction)
                        .tint(WiltedTheme.color(.progress, scheme: colorScheme))
                        .frame(width: 60)
                } else {
                    WiltedLoadingMotif(size: .compact)
                }
            }
            Text(row.label).lineLimit(2)
            if row.isRunning {
                // Beside the run it stops. Play keeps its slot: the old cut is
                // playable for the whole run.
                Button { model.cancelEpisodePreparation(episode) } label: {
                    Label("Stop preparing again", systemImage: "stop.circle")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Stop preparing again")
                .accessibilityLabel("Stop preparing \(episode.title) again")
                .accessibilityIdentifier("wilted-larder-stop-\(episode.id)")
            }
        }
        .wiltedFont(.utility)
        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-larder-prepare-again-status-\(episode.id)")
    }

    /// The short cause beside a failed preparation's Retry: the typed cause
    /// from this session, or a plain "failed" for a failure found at launch.
    func preparationFailureCause(_ episode: WiltedMacEpisode, group: WiltedMacLarderGroup) -> String? {
        guard case .failed(let message) = episode.preparationState else { return nil }
        if let cause = model.preparationFailureCauses[episode.id] { return cause }
        if group == .available {
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "Preparation failed"
    }

    /// What a queued or off-peak-waiting row says, from the current Transcription
    /// setting: queued episodes take their location when they start (W-INV-054).
    var queuedLabel: String {
        model.automationSettings.transcriptionModel.location.queuedLabel
    }

    /// Wording for an off-peak deferred row: "Prepare now" button, "Waiting for off-peak" status.
    var deferredPresentation: WiltedMacLarderRowActionPresentation {
        WiltedMacLarderRowActionPresentation(
            kind: .deferredForOffPeak,
            location: model.automationSettings.transcriptionModel.location.settingsControlLabel)
    }

    /// Deferred presentation for one episode: a Cloud-limit takeover waits for
    /// this Mac even while Google Cloud remains selected.
    func deferredPresentation(for episode: WiltedMacEpisode) -> WiltedMacLarderRowActionPresentation {
        let location = model.isDeferredCloudLimitTakeover(episode.id)
            ? WiltedTranscriptionLocation.onThisMac.settingsControlLabel
            : model.automationSettings.transcriptionModel.location.settingsControlLabel
        return WiltedMacLarderRowActionPresentation(kind: .deferredForOffPeak, location: location)
    }

    /// Wording for a plain queued row: "Cancel" button, "Queued" status.
    var queuedPresentation: WiltedMacLarderRowActionPresentation {
        WiltedMacLarderRowActionPresentation(
            kind: .queued,
            location: model.automationSettings.transcriptionModel.location.settingsControlLabel)
    }

    /// This installed view resolves appearance and keeps every lifecycle action in one slot.
    func nextStepControl(_ episode: WiltedMacEpisode, group: WiltedMacLarderGroup) -> some View {
        WiltedMacLarderNextStepControl(larder: self, episode: episode, group: group)
    }

    @ViewBuilder func nextStepContents(_ episode: WiltedMacEpisode, group: WiltedMacLarderGroup, scheme colorScheme: ColorScheme) -> some View {
        switch group {
        case .playable:
            if model.isEpisodeFinished(episode) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .help("Played")
                    .accessibilityLabel("Played")
                    .accessibilityIdentifier("wilted-larder-played-\(episode.id)")
            } else {
                let opening = model.playbackCommands.pending?.command.kind == .select
                    && model.playbackCommands.pending?.command.itemID == episode.id
                Button { model.playLarderEpisode(episode) } label: {
                    if opening { WiltedLoadingMotif(size: .compact) }
                    else {
                        WiltedMacReadyPlayIcon()
                    }
                }
                .labelStyle(.iconOnly)
                .disabled(opening)
                .help(opening ? "Opening episode" : "Play now")
                .accessibilityLabel(opening ? "Opening \(episode.title)" : "Play \(episode.title) now")
                .accessibilityIdentifier("wilted-larder-play-\(episode.id)")
            }
        case .downloaded:
            if model.isDeferredForOffPeak(episode.id) {
                let startupWait = model.startupRetryHelp(for: episode.id)
                let presentation = deferredPresentation(for: episode)
                Button { model.prepareDeferredEpisodeNow(episode) } label: {
                    Text(presentation.buttonTitle).lineLimit(1).minimumScaleFactor(0.8)
                }
                    .help(presentation.help)
                    .accessibilityLabel(presentation.accessibilityLabel(episodeTitle: episode.title))
                    .accessibilityIdentifier("wilted-larder-prepare-now-\(episode.id)")
                if let startupWait {
                    Button { model.cancelEpisodePreparation(episode) } label: {
                        Label("Cancel retry", systemImage: "stop.circle")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Cancel the queued retry")
                    .accessibilityLabel("Cancel retry for \(episode.title)")
                    .accessibilityHint(startupWait)
                    .accessibilityIdentifier("wilted-larder-stop-\(episode.id)")
                }
            } else if case .preparing(let stage) = episode.preparationState {
                stopPreparationButton(episode, stage: stage)
            } else if case .failed = episode.preparationState {
                retryPreparationButton(episode)
            } else {
                prepareButton(episode)
            }
        case .available:
            if !episode.downloadState.isInFlight, case .preparing = episode.preparationState {
                stopPreparationButton(episode, stage: nil)
            } else if !episode.downloadState.isInFlight, case .failed = episode.preparationState {
                retryPreparationButton(episode)
            } else {
                switch episode.downloadState {
                case .queued:
                    Button { model.cancelEpisodeDownload(episode) } label: { Text("Queued") }
                        .help("Cancel queued download")
                        .accessibilityLabel("Cancel download \(episode.title)")
                        .accessibilityIdentifier("wilted-larder-cancel-\(episode.id)")
                case .downloading(let received, let expected):
                    Button { model.cancelEpisodeDownload(episode) } label: {
                        if let expected, expected > 0 {
                            ProgressView(value: min(1, max(0, Double(received) / Double(expected))))
                                .frame(width: 28)
                        } else { WiltedLoadingMotif(size: .compact) }
                    }
                    .help("Cancel download")
                    .accessibilityLabel("Cancel download \(episode.title)")
                    .accessibilityIdentifier("wilted-larder-cancel-\(episode.id)")
                case .failed, .cancelled:
                    Button { model.retryEpisodeDownload(episode) } label: { Label("Retry", systemImage: "arrow.clockwise") }
                        .labelStyle(.iconOnly).help("Retry download")
                        .accessibilityLabel("Retry \(episode.title)")
                        .accessibilityIdentifier("wilted-larder-retry-\(episode.id)")
                case .notDownloaded, .completed:
                    if showsCloudPrepareButton(for: episode) {
                        prepareButton(episode)
                    } else {
                        Button { model.downloadEpisode(episode) } label: { Label("Download", systemImage: "arrow.down.circle") }
                            .labelStyle(.iconOnly).help("Download")
                            .accessibilityLabel("Download \(episode.title)")
                            .accessibilityIdentifier("wilted-larder-download-\(episode.id)")
                    }
                }
            }
        }
    }

    @ViewBuilder private func stopPreparationButton(_ episode: WiltedMacEpisode, stage: String?) -> some View {
        let queued = queuedPresentation
        let isQueuedStage = stage == WiltedMacModel.preparationQueuedStage
        Button { model.cancelEpisodePreparation(episode) } label: {
            if isQueuedStage { Text(queued.buttonTitle) }
            else if let fraction = model.preparationFraction(forEpisode: episode.id) {
                ProgressView(value: fraction).frame(width: 28)
            } else { WiltedLoadingMotif(size: .compact) }
        }
        .help(isQueuedStage ? queued.help : "Stop preparing")
        .accessibilityLabel(isQueuedStage
            ? queued.accessibilityLabel(episodeTitle: episode.title) : "Stop preparing \(episode.title)")
        .accessibilityIdentifier("wilted-larder-stop-\(episode.id)")
    }

    private func retryPreparationButton(_ episode: WiltedMacEpisode) -> some View {
        Button { model.prepareEpisode(episode) } label: { Label("Retry", systemImage: "arrow.clockwise") }
            .labelStyle(.iconOnly).help("Retry preparation")
            .accessibilityLabel("Retry preparing \(episode.title)")
            .accessibilityIdentifier("wilted-larder-retry-\(episode.id)")
    }

    private func prepareButton(_ episode: WiltedMacEpisode) -> some View {
        Button("Prepare") { model.prepareEpisode(episode) }
            .help("Prepare episode")
            .accessibilityLabel("Prepare \(episode.title)")
            .accessibilityIdentifier("wilted-larder-prepare-\(episode.id)")
    }
}

/// A single primary action column for all playable items, including articles.
struct WiltedMacReadyPlayIcon: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Image(systemName: "play.fill")
            .frame(width: 32, height: 32)
            .foregroundStyle(WiltedTheme.color(.card, scheme: colorScheme))
            .background(Circle().fill(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme)))
    }
}

/// A morning report's artwork: the produce tile's shape with a sunrise, since a report has no show.
struct WiltedMacReportTile: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.wiltedTextScale) private var textScale
    let size: CGFloat

    var body: some View {
        let side = WiltedTheme.scaled(size, scale: textScale)
        RoundedRectangle(cornerRadius: WiltedTheme.Radius.control)
            .fill(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme).opacity(0.2))
            .frame(width: side, height: side)
            .overlay(
                Image(systemName: "sun.horizon.fill")
                    .font(.system(size: side * 0.5))
                    .foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
            )
    }
}

/// Resolves the row's environment inside the installed hierarchy, including focused native renders.
private struct WiltedMacLarderRowContent: View {
    let larder: WiltedMacLarderView
    let episode: WiltedMacEpisode
    let position: Int
    let count: Int
    let showsGroupName: Bool
    let nextLabel: String?
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        larder.rowContent(episode, position: position, count: count, showsGroupName: showsGroupName, nextLabel: nextLabel, scheme: colorScheme)
    }
}

private struct WiltedMacLarderNextStepControl: View {
    let larder: WiltedMacLarderView
    let episode: WiltedMacEpisode
    let group: WiltedMacLarderGroup
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        larder.nextStepContents(episode, group: group, scheme: colorScheme)
            .controlSize(.small)
            .buttonStyle(WiltedMacLarderActionStyle())
            .frame(width: WiltedMacLarderView.readyActionSlotWidth, height: 32)
    }
}

struct WiltedMacThreeLineNotesTitle: View {
    let episode: WiltedMacEpisode
    let source: WiltedMacEpisodeInfoSource
    @State private var isPresented = false
    var body: some View {
        WiltedMacEpisodeNotesTitle(episode: episode, prefix: "wilted-larder", isPresented: $isPresented, titleLineLimit: 1) {
            WiltedMacEpisodeNotes(episode: episode, prefix: "wilted-larder", source: source) { EmptyView() }
        }
    }
}

/// Makes the visible label and click target identical across row lifecycle states.
struct WiltedMacLarderActionStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: WiltedMacLarderView.readyActionSlotWidth, height: 32)
            .background(WiltedTheme.color(.card, scheme: colorScheme).opacity(configuration.isPressed ? 0.6 : 1))
            .clipShape(RoundedRectangle(cornerRadius: WiltedTheme.Radius.control))
            .contentShape(Rectangle())
    }
}

extension WiltedTranscriptionLocation {
    /// "Queued · Google Cloud" or "Queued · On this Mac".
    var queuedLabel: String { "Queued · \(settingsControlLabel)" }
}
