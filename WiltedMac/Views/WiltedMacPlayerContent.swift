import AppKit
import SwiftUI
import WiltedDomain
import WiltedLibrary

struct WiltedMacPlayerContent: View {
    @Bindable var model: WiltedMacModel
    @Environment(\.colorScheme) var colorScheme
    @Binding var presentation: WiltedMacPlayerSection?
    let layout: WiltedMacPlayerLayout
    private let focusRequest: WiltedMacPlayerSection?
    let onCollapse: (WiltedMacPlayerSection) -> Void
    private let onSelect: (WiltedMacPlayerSection) -> Void
    @FocusState var primaryTransportFocused: Bool
    @FocusState private var keyboardFocus: WiltedMacPlayerSection?
    @AccessibilityFocusState private var accessibilityFocus: WiltedMacPlayerSection?

    init(
        model: WiltedMacModel,
        presentation: Binding<WiltedMacPlayerSection?>,
        layout: WiltedMacPlayerLayout,
        focusRequest: WiltedMacPlayerSection?,
        onCollapse: @escaping (WiltedMacPlayerSection) -> Void,
        onSelect: @escaping (WiltedMacPlayerSection) -> Void = { _ in }
    ) {
        self.model = model
        _presentation = presentation
        self.layout = layout
        self.focusRequest = focusRequest
        self.onCollapse = onCollapse
        self.onSelect = onSelect
    }

    /// The chapter line and its previous and next steps.
    private func chapterControls(title: String) -> some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
            Spacer(minLength: 0)
            transport("chevron.left", label: "Previous chapter", id: "wilted-player-previous-chapter") {
                model.selectPreviousChapter()
            }
            .disabled(!model.canSelectPreviousChapter)
            VStack(spacing: 2) {
                Text(title)
                    .lineLimit(1)
                    .wiltedFont(.body)
                    .accessibilityIdentifier("wilted-player-chapter-title")
                if let position = model.currentChapterPositionLabel {
                    Text(position)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityIdentifier("wilted-player-chapter-position")
                }
            }
            .frame(minWidth: 220)
            if model.canShowPodcastChapterList { WiltedMacPodcastChapterMenu(model: model) }
            transport("chevron.right", label: "Next chapter", id: "wilted-player-next-chapter") {
                model.selectNextChapter()
            }
            .disabled(!model.canSelectNextChapter)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-player-chapters")
    }

    /// Chooses the exact spoken, pending, or last-spoken story, never an unrelated recent row.
    static func selectHeadlineCard(
        speaking bulletin: Bulletin?, lastSpokenStoryID: String?, pendingStoryID: String? = nil,
        projection: LibraryHeadlineProjection?
    ) -> LibraryHeadlineStory? {
        let stories = (projection?.recent ?? []) + (projection?.saved ?? [])
        if let bulletin, bulletin.kind == .headline {
            let storyID = bulletin.headlineStoryID
            if let story = stories.first(where: { $0.id == storyID }) { return story }
            if let storyID, let publisherID = bulletin.publisherID,
               let publisherName = bulletin.publisherName, let title = bulletin.headline {
                let seenAt = bulletin.publishedAt ?? bulletin.issuedAt
                if let snapshot = try? LibraryHeadlineStory(
                    id: storyID, title: title, publisherID: publisherID, publisherName: publisherName,
                    link: bulletin.link, publishedAt: bulletin.publishedAt,
                    firstSeenAt: seenAt, lastSeenAt: bulletin.issuedAt) {
                    return snapshot
                }
            }
        }
        if let id = pendingStoryID, let story = stories.first(where: { $0.id == id }) { return story }
        if let id = lastSpokenStoryID, let story = stories.first(where: { $0.id == id }) { return story }
        return nil
    }

    var body: some View {
        VStack(spacing: WiltedTheme.Spacing.small) {
            if layout == .fullWindow {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Now Playing")
                            .wiltedFont(.display)
                        if presentation != .notes {
                            Text(presentation?.title ?? "")
                                .wiltedFont(.utility)
                                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        }
                    }
                    Spacer()
                    Button("Collapse") { collapsePresentation() }
                        .accessibilityIdentifier("wilted-player-collapse")
                }
            }
            if layout == .mini {
                miniRow
            } else if model.hasCurrentPlayback {
                #if canImport(WiltedProducer)
                if let bulletin = model.speakingBulletin, bulletin.kind == .alert {
                    WiltedMacBulletinBanner(
                        text: bulletin.text, isAlert: true, originalText: bulletin.originalText,
                        officialURL: bulletin.link) {
                        model.skipSpokenBulletin()
                    }
                }
                #endif
                HStack(spacing: WiltedTheme.Spacing.medium) {
                artwork
                VStack(alignment: .leading, spacing: 2) {
                    WiltedMacPlayerEpisodeTitle(
                        model: model, title: title, font: .body, titleLineLimit: 1,
                        labelIdentifier: "wilted-player-item-title")
                    Text(detail)
                        .lineLimit(1)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityLabel(detail)
                    WiltedMacSavedTimeLine(
                        text: model.currentEpisodeTimeSavedSummary,
                        identifier: "wilted-player-time-saved"
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Label hidden and width unconstrained: with both, an 82pt
                // picker showed "Speed" and clipped the value to a sliver.
                Picker("Speed", selection: Binding(
                    get: { model.playbackRate }, set: { model.setPlaybackRate($0) }
                )) {
                    ForEach(PlaybackSpeeds.all, id: \.self) {
                        Text("\($0, specifier: "%g")×").tag($0)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!model.hasCurrentPlayback)
                .accessibilityLabel("Speed")
                .accessibilityIdentifier("wilted-player-speed")

                if model.isPodcastPlayback {
                    Menu {
                        Button("Use this speed for this show") {
                            Task { await model.savePlaybackSpeedForCurrentShow(model.playbackRate) }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .frame(minWidth: 24, minHeight: 24)
                    }
                    .buttonStyle(.borderless)
                    .help("Show speed options")
                    .accessibilityLabel("Show speed options")
                    .accessibilityIdentifier("wilted-player-use-speed-for-show")
                }

                WiltedMacPlaybackShareLink(model: model)
            }
            WiltedMacSpeedSaveLine(model: model)

            HStack(spacing: WiltedTheme.Spacing.medium) {
                transport("backward.end.fill", label: "Previous episode", id: "wilted-player-previous") {
                    model.previousPlayback()
                }
                .disabled(!model.canSelectPreviousEpisode)
                .keyboardShortcut(.leftArrow, modifiers: [.command, .shift])
                transport("gobackward.15", label: "Rewind 15 seconds", id: WiltedScreenCopy.playerRewindIdentifier) {
                    model.rewind()
                }
                .disabled(!model.hasCurrentPlayback)
                .keyboardShortcut(.leftArrow, modifiers: .command)
                transport(
                    model.isPlaying ? "pause.fill" : "play.fill",
                    label: model.isPlaying ? "Pause" : "Play",
                    id: WiltedScreenCopy.playerPlayPauseIdentifier
                ) {
                    model.togglePlayback()
                }
                .disabled(!model.hasCurrentPlayback)
                .focusable()
                .focused($primaryTransportFocused)
                .focusEffectDisabled(hidesTransportFocusRing)
                .onKeyPress(.space) {
                    guard model.hasCurrentPlayback else { return .ignored }
                    model.togglePlayback()
                    return .handled
                }
                transport("goforward.30", label: "Skip forward 30 seconds", id: WiltedScreenCopy.playerForwardIdentifier) {
                    model.forward()
                }
                .disabled(!model.hasCurrentPlayback)
                .keyboardShortcut(.rightArrow, modifiers: .command)
                transport("forward.end.fill", label: "Next episode", id: "wilted-player-next") {
                    model.nextPlayback()
                }
                .disabled(!model.canSelectNextEpisode)
                .keyboardShortcut(.rightArrow, modifiers: [.command, .shift])
                Button("Restart") { model.restartPlayback() }
                    .disabled(!model.hasCurrentPlayback)
                    .keyboardShortcut("r", modifiers: .command)
                    .accessibilityIdentifier("wilted-player-restart")
                // Beside Restart because they are the same kind of decision
                // about the whole episode rather than about the playhead: one
                // says start over, the other says done with it. The label goes
                // past tense once the press has nothing left to do, which is
                // the only thing on this row that changes, so the press is
                // visible. It follows the retirement rather than the written
                // record: an episode marked finished but still on the shelf
                // still has the half the listener can see left to do.
                Button(model.playbackCompletionIsSettled ? "Completed" : "Mark completed") {
                    model.markCurrentPlaybackCompleted()
                }
                .disabled(!model.hasCurrentPlayback || model.playbackCompletionIsSettled)
                .accessibilityIdentifier("wilted-player-mark-completed")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("wilted-player-keyboard-transports")

            // A book plays as one file with chapter marks: the chapter under the playhead, and steps
            // that seek within the file. Absent for episodes and for books without marks.
            if let chapterTitle = model.currentChapterTitle {
                chapterControls(title: chapterTitle)
            }

            // One row where the window has the room; below that the scrubber keeps its own line and
            // the section buttons and volume wrap beneath it, so nothing runs past the window at
            // `WiltedMacShellLayout.windowMinimumWidth`.
            ViewThatFits(in: .horizontal) {
                HStack {
                    scrubber.frame(minWidth: Self.scrubberMinimumWidth)
                    progressReadout
                    sectionButtons
                    volumeControl
                }
                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                    HStack {
                        scrubber
                        progressReadout
                    }
                    WiltedMacFlowLayout {
                        sectionButtons
                        volumeControl
                    }
                }
            }

            // Under the scrubber here too, as in the side pane: a narrow window has no side pane,
            // so the rail and the full-window player are then the only places to give ad feedback.
            #if canImport(WiltedProducer)
            WiltedMacAdFeedbackBar(model: model)
            #endif

            if model.playbackError != nil,
               model.playbackCommands.pending?.usesPlayPauseButtonFeedback != true {
                // The status is the sole fault sentence. This container keeps
                // the established recovery identifier without rendering it a
                // second time.
                VStack(alignment: .leading, spacing: 0) {
                    playbackStatus
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("wilted-player-recoverable-error")
            } else {
                playbackStatus
            }

            if let presentation {
                Divider()
                expandedContent(presentation)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            // Play progress belongs to its button, never an inserted row.
            if let status = model.playbackOperationStatus, status != model.playbackStatusMessage,
               status != WiltedMacPlaybackCopy.starting {
                Text(status)
                    .wiltedFont(.utility)
                    .accessibilityIdentifier("wilted-player-operation-status")
            }
            } else {
                minimizedIdlePlayer
            }
        }
        .onExitCommand {
            collapsePresentation()
        }
        .task(id: model.hasCurrentPlayback) {
            guard model.hasCurrentPlayback else { return }
            await Task.yield()
            if layout != .fullWindow, presentation == nil, keyboardFocus == nil {
                primaryTransportFocused = true
            }
            await model.subscribeToPlaybackReadout()
        }
        .task(id: focusRequest) {
            guard layout == .rail, let focusRequest else { return }
            await Task.yield()
            keyboardFocus = focusRequest
        }
    }

    /// The least the scrubber is given on the one-row form; below it the row wraps instead.
    static let scrubberMinimumWidth: CGFloat = 140

    // The slider's label is for assistive technology only. Left visible, it drew "Playback position"
    // beside the control and took width the scrubber needs.
    private var scrubber: some View {
        Slider(value: Binding(
            get: { model.playbackPositionSeconds }, set: { model.scrub(to: $0) }
        ), in: 0...max(1, model.playbackDurationSeconds)) {
            Text("Playback position")
        }
        .labelsHidden()
        .disabled(!model.hasCurrentPlayback)
        .accessibilityLabel("Playback position")
        .accessibilityValue(model.playbackProgressSpokenLabel)
        .accessibilityIdentifier("wilted-player-scrubber")
    }

    var progressReadout: some View {
        Text(model.playbackProgressLabel)
            .wiltedFont(.utility)
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder private var sectionButtons: some View {
        expansionButton("Transcript", expansion: .transcript, id: "wilted-player-transcript")
        // Show notes belong to episodes; an article has its own text.
        if model.currentEpisode != nil {
            expansionButton("Notes", expansion: .notes, id: "wilted-player-notes")
        }
        if model.selectedNavigation != .larder {
            Button("Larder (\(model.larderUpcomingEpisodeIDs.count))") {
                presentation = nil
                model.openLarder()
            }
                .accessibilityLabel("Open Larder with \(model.larderUpcomingEpisodeIDs.count) episodes")
                .accessibilityIdentifier("wilted-player-menu")
        }

        if model.audioRouteFault {
            Button("Recover audio") { model.recoverAudioRoute() }
                .accessibilityIdentifier("wilted-player-route-recovery")
        }
    }

    private var volumeControl: some View {
        HStack {
            Image(systemName: "speaker.fill")
                .accessibilityHidden(true)
            Slider(value: Binding(
                get: { model.playbackVolume }, set: { model.setPlaybackVolume($0) }
            ), in: 0...1)
            .frame(width: 90)
            .disabled(!model.hasCurrentPlayback)
            .accessibilityLabel("Volume")
            .accessibilityIdentifier("wilted-player-volume")
        }
    }

    @ViewBuilder
    private func expansionButton(
        _ label: String,
        expansion target: WiltedMacPlayerSection,
        id: String
    ) -> some View {
        // The same button closes what it opened, and says so: the pane pushes
        // the list up rather than covering it, and nothing else on screen
        // explained how to get the room back.
        //
        // Both titles are laid out, with only one visible, so the control keeps
        // one width across the toggle. Letting it resize left the focus ring
        // drawn at the wider "Hide ..." size after the title had gone back to
        // the short one, and a toggle that changes width under the pointer is
        // the wrong behaviour regardless of the ring.
        Button {
            toggle(target)
        } label: {
            ZStack {
                Text("Hide \(label)").hidden()
                Text(presentation == target ? "Hide \(label)" : label)
            }
        }
        .accessibilityLabel(presentation == target ? "Hide \(label)" : label)
        .focusable()
        .focused($keyboardFocus, equals: target)
        .onKeyPress(.space) {
            toggle(target)
            return .handled
        }
        .onKeyPress(.escape) {
            guard presentation != nil else { return .ignored }
            collapsePresentation()
            return .handled
        }
        .accessibilityFocused($accessibilityFocus, equals: target)
        .accessibilityValue(presentation == target ? "Expanded" : "Collapsed")
        .accessibilityIdentifier(id)
    }

    private func toggle(_ target: WiltedMacPlayerSection) {
        if presentation == target {
            collapsePresentation()
        } else {
            presentation = target
            if layout == .fullWindow {
                onSelect(target)
            }
            primaryTransportFocused = false
            Task { @MainActor in
                await Task.yield()
                keyboardFocus = target
            }
        }
    }

}

/// Share for what is playing: an article's or an episode's own page when there is one, otherwise
/// the title and show, which says so. Never the subscription feed.
struct WiltedMacPlaybackShareLink: View {
    let model: WiltedMacModel

    var body: some View {
        #if canImport(WiltedProducer)
        WiltedMacShareComposer(model: model)
            .id(model.shareComposerSelectionIdentity)
        #else
        WiltedMacPlaybackShareItems(model: model)
        #endif
    }
}

struct WiltedMacPlaybackShareItems: View {
    let model: WiltedMacModel

    var body: some View {
        if let shareURL = model.currentPlaybackShareURL {
            ShareLink(
                item: shareURL,
                subject: Text(model.currentPlaybackShareTitle),
                message: Text(model.currentPlaybackShareMessage)
            ) { Text("Share link") }
            .help("Share")
        } else if let shareText = model.currentPlaybackShareText {
            ShareLink(
                item: shareText,
                subject: Text(model.currentPlaybackShareTitle),
                message: Text(model.currentPlaybackShareMessage)
            ) {
                Text("Share episode details")
            }
            .help("Share the episode title, show, and listening link.")
            .accessibilityHint("Share the episode title, show, and listening link.")
        }
    }
}

/// What the player shows while a spoken bulletin holds playback: the text being read, and Skip.
struct WiltedMacBulletinBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    let isAlert: Bool
    let originalText: String?
    let officialURL: URL?
    @State private var showOriginalText: Bool
    let onSkip: () -> Void

    init(text: String, isAlert: Bool, originalText: String? = nil, officialURL: URL? = nil,
         originalTextExpanded: Bool = false, onSkip: @escaping () -> Void) {
        self.text = text
        self.isAlert = isAlert
        self.originalText = originalText
        self.officialURL = officialURL
        _showOriginalText = State(initialValue: originalTextExpanded)
        self.onSkip = onSkip
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
            HStack(spacing: WiltedTheme.Spacing.small) {
                Image(systemName: isAlert ? "exclamationmark.triangle.fill" : "newspaper.fill")
                    .foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                    .accessibilityHidden(true)
                Text(text)
                    .wiltedFont(.body)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: onSkip) { Label("Skip", systemImage: "forward.end.fill") }
                    .labelStyle(.iconOnly)
                    .help("Skip")
                    .accessibilityLabel("Skip bulletin")
                    .accessibilityIdentifier("wilted-player-bulletin-skip")
            }
            if isAlert, originalText != nil || officialURL != nil {
                if let originalText {
                    DisclosureGroup(isExpanded: $showOriginalText) {
                        Text(originalText)
                            .wiltedFont(.utility)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("wilted-player-bulletin-original-text")
                        if let officialURL {
                            Link("Open full NWS alert", destination: officialURL)
                                .wiltedFont(.utility)
                        }
                    } label: {
                        Text("Read original NWS alert")
                            .wiltedFont(.utility)
                    }
                    .accessibilityIdentifier("wilted-player-bulletin-original")
                } else if let officialURL {
                    Link("Open full NWS alert", destination: officialURL)
                        .wiltedFont(.utility)
                        .accessibilityIdentifier("wilted-player-bulletin-original-link")
                }
            }
        }
        .padding(WiltedTheme.Spacing.small)
        .background(
            RoundedRectangle(cornerRadius: WiltedTheme.Radius.control)
                .fill(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme).opacity(0.15)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(isAlert ? "Weather alert" : "News headline"): \(text)")
        .accessibilityIdentifier("wilted-player-bulletin-banner")
    }
}
