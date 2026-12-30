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
    @FocusState var primaryTransportFocused: Bool
    @FocusState private var keyboardFocus: WiltedMacPlayerSection?
    @AccessibilityFocusState private var accessibilityFocus: WiltedMacPlayerSection?

    init(
        model: WiltedMacModel,
        presentation: Binding<WiltedMacPlayerSection?>,
        layout: WiltedMacPlayerLayout,
        focusRequest: WiltedMacPlayerSection?
    ) {
        self.model = model
        _presentation = presentation
        self.layout = layout
        self.focusRequest = focusRequest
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

    @State private var showingMore = false

    var body: some View {
        VStack(spacing: WiltedTheme.Spacing.small) {
            if model.isAutomaticAdvancing && !model.hasCurrentPlayback {
                minimizedIdlePlayer
            } else if layout == .mini {
                miniRow
            } else if model.hasCurrentPlayback || model.currentListenNextStory != nil {
                #if canImport(WiltedProducer)
                if let bulletin = model.speakingBulletin, bulletin.kind == .alert {
                    WiltedMacBulletinBanner(
                        text: bulletin.text, isAlert: true, originalText: bulletin.originalText,
                        officialURL: bulletin.link) {
                        model.skipSpokenBulletin()
                    }
                }
                #endif
                ViewThatFits(in: .horizontal) {
                    wideBand
                    compactBand
                }
                .frame(minWidth: 0, maxWidth: .infinity)
                WiltedMacSpeedSaveLine(model: model)
                playbackStatus
                if let message = model.queueUI.captureMessage { Text(message).wiltedFont(.utility) }
                if let status = model.playbackOperationStatus, status != model.playbackStatusMessage,
                   status != WiltedMacPlaybackCopy.starting {
                    Text(status).wiltedFont(.utility)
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
            if presentation == nil, keyboardFocus == nil {
                primaryTransportFocused = true
            }
            await model.subscribeToPlaybackReadout()
        }
        .task(id: focusRequest) {
            guard layout == .rail, let focusRequest else { return }
            await Task.yield()
            guard !Task.isCancelled, presentation == nil else { return }
            keyboardFocus = focusRequest
            accessibilityFocus = focusRequest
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

    private var identity: some View {
        HStack(spacing: WiltedTheme.Spacing.medium) {
            artwork
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                if let story = model.currentListenNextStory {
                    Text(story.title).wiltedFont(.title).lineLimit(1)
                    Text(story.publisherName).wiltedFont(.utility).lineLimit(1)
                } else {
                    WiltedMacPlayerEpisodeTitle(model: model, title: title, font: .title,
                        titleLineLimit: 1, labelIdentifier: "wilted-player-item-title")
                    Text(detail).wiltedFont(.utility).lineLimit(1).help(detail)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
                // A pending Play is answered by its button. Keep the current
                // device line until the command settles so the timeline stays put.
                if model.playbackCommands.pending?.usesPlayPauseButtonFeedback == true
                    || model.playbackStatusMessage == "Playing" || model.playbackStatusMessage == "Paused" {
                    Text(model.isPlaying ? "Playing on this Mac" : "Paused on this Mac")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                }
                if let status = model.queuePrecedence {
                    Text(status).wiltedFont(.utility).lineLimit(2).help(status)
                        .accessibilityIdentifier("wilted-queue-precedence")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var timeline: some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
            Text(WiltedMacScrubberLabels.elapsed(model.playbackPositionSeconds)).fixedSize()
            scrubber.frame(minWidth: Self.scrubberMinimumWidth)
            Text(WiltedMacScrubberLabels.remaining(position: model.playbackPositionSeconds,
                                                    duration: model.playbackDurationSeconds)).fixedSize()
        }
        .monospacedDigit()
        .wiltedFont(.utility)
    }

    private var controls: some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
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
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-player-keyboard-transports")
    }

    private var speed: some View {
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
    }

    private var wideBand: some View {
        HStack(spacing: WiltedTheme.Spacing.xLarge) {
            identity.frame(minWidth: WiltedTheme.scaled(260, scale: model.textScale),
                           idealWidth: WiltedTheme.scaled(260, scale: model.textScale),
                           maxWidth: .infinity)
            VStack(spacing: WiltedTheme.Spacing.medium) {
                HStack { controls; speed }
                timeline
            }
            .frame(width: WiltedTheme.scaled(340, scale: model.textScale))
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.large) {
                HStack { transcript; completion; more }
                HStack { WiltedMacAdFeedbackBar(model: model); Spacer(minLength: 0); clip }
            }
            .frame(minWidth: WiltedTheme.scaled(374, scale: model.textScale))
        }
        .padding(.horizontal, WiltedTheme.Spacing.large)
        .padding(.vertical, WiltedTheme.Spacing.medium)
    }

    private var compactBand: some View {
        VStack(spacing: WiltedTheme.Spacing.small) {
            HStack { identity; controls }
            timeline
            HStack { transcript; speed; completion; more }
            if model.offersQueueClip || model.offersAdFeedback || model.adFeedback.acknowledgement != nil {
                HStack { WiltedMacAdFeedbackBar(model: model); Spacer(minLength: 0); clip }
            }
        }
    }

    private var transcript: some View {
        expansionButton("Transcript", expansion: .transcript, id: "wilted-player-transcript")
    }

    private var completion: some View {
        Button(model.playbackCompletionIsSettled ? "Completed" : "Mark completed") {
            model.markCurrentPlaybackCompleted()
        }
        .disabled(!model.hasCurrentPlayback || model.playbackCompletionIsSettled)
        .accessibilityIdentifier("wilted-player-mark-completed")
    }

    @ViewBuilder private var clip: some View {
        if model.offersQueueClip {
            Button {
                showingMore = false
                Task { await model.saveQueueClip() }
            } label: {
                if model.queueUI.capturing { WiltedLoadingMotif(size: .compact) }
                else { Label("Save clip", systemImage: "bookmark") }
            }
            .help("Save the last 30 seconds")
            .disabled(model.queueUI.capturing)
            .accessibilityIdentifier("wilted-player-save-clip")
        }
    }

    private var more: some View {
        Button("More") { showingMore.toggle() }
            .focusable()
            .focused($keyboardFocus, equals: .notes)
            .accessibilityFocused($accessibilityFocus, equals: .notes)
            .help("More playback actions")
            .accessibilityIdentifier("wilted-player-menu")
            .popover(isPresented: $showingMore) {
                WiltedMacPlaybackActions(model: model, showingMore: $showingMore) { toggle(.notes) }
            }
    }

    @ViewBuilder
    private func expansionButton(
        _ label: String,
        expansion target: WiltedMacPlayerSection,
        id: String
    ) -> some View {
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
            primaryTransportFocused = false
            Task { @MainActor in
                await Task.yield()
                keyboardFocus = target
            }
        }
    }

}

/// More has its own appearance and focus environment when presented in a popover.
struct WiltedMacPlaybackActions: View {
    @Bindable var model: WiltedMacModel
    @Binding var showingMore: Bool
    let openNotes: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            if model.currentEpisode != nil {
                Button("Notes") {
                    showingMore = false
                    openNotes()
                }
                .accessibilityIdentifier("wilted-player-notes")
            }
            if let title = model.currentChapterTitle { chapterControls(title: title) }
            volumeControl
            if model.isPodcastPlayback, model.currentEpisode?.isAudiobook == false {
                Button("Use this speed for this show") {
                    Task { await model.savePlaybackSpeedForCurrentShow(model.playbackRate) }
                }
                .accessibilityIdentifier("wilted-player-use-speed-for-show")
            }
            WiltedMacSavedTimeLine(text: model.currentEpisodeTimeSavedSummary,
                                   identifier: "wilted-player-time-saved")
            WiltedMacPlaybackShareLink(model: model)
            Button("Restart") { showingMore = false; model.restartPlayback() }
                .accessibilityIdentifier("wilted-player-restart")
            if model.audioRouteFault {
                Button("Recover audio") { showingMore = false; model.recoverAudioRoute() }
                    .accessibilityIdentifier("wilted-player-route-recovery")
            }
        }
        .padding(WiltedTheme.Spacing.large)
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

    /// The chapter line and its previous and next steps.
    private func chapterControls(title: String) -> some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
            Spacer(minLength: 0)
            chapterButton("chevron.left", label: "Previous chapter", id: "wilted-player-previous-chapter") {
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
            chapterButton("chevron.right", label: "Next chapter", id: "wilted-player-next-chapter") {
                model.selectNextChapter()
            }
            .disabled(!model.canSelectNextChapter)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-player-chapters")
    }

    private func chapterButton(
        _ symbol: String, label: String, id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol).wiltedSquare(28)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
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
