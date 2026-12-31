import AppKit
import SwiftUI
import WiltedDomain

// MARK: - Larder

/// The list and the work area consume the same projection. The current
/// episode keeps its durable queue index while the transport owns its row.
struct WiltedMacLarderView: View {
    static let readyActionSlotWidth: CGFloat = 64
    static let trailingActionSlotsWidth: CGFloat = 58

    @Bindable var model: WiltedMacModel
    let paneMode: WiltedMacPaneMode
    let sidebarMode: WiltedMacSidebarMode
    /// The full reader covers this view, so the side column builds no transcript beneath it.
    let readerOpen: Bool

    init(
        model: WiltedMacModel,
        paneMode: WiltedMacPaneMode,
        sidebarMode: WiltedMacSidebarMode = .rail,
        policyBoard: WiltedMacFeedPolicyBoard? = nil,
        readerOpen: Bool = false
    ) {
        self.model = model
        self.paneMode = paneMode
        self.sidebarMode = sidebarMode
        self.readerOpen = readerOpen
        _feedPolicyBoard = State(initialValue: policyBoard ?? WiltedMacFeedPolicyBoard(model: model))
    }
    @Environment(\.colorScheme) var colorScheme
    @State var pendingGroupClear: WiltedMacLarderSection?
    @State var dropTargetID: String?
    /// The reviewed unlink waiting for the owner's confirmation.
    @State var unlinkReview: WiltedMacLinkedEpisodeUnlink?
    @State private var presentedShowSettings: LarderShowSettingsPresentation?
    @State var feedPolicyBoard: WiltedMacFeedPolicyBoard
    @State private var searchFocusAction: (() -> Void)?

    @FocusState var focusedRow: String?
    @State var showingFilters = false
    @State private var showingSearch = false
    @State private var follows = true
    @State private var wasWide = false

    var body: some View {
        GeometryReader { proxy in
            let snapshot = model.queuePresentation
            let wide = proxy.size.width >= WiltedMacShellLayout.sidePaneMinimumWidth(scale: model.textScale)
            let workRequested = model.navigationState.sideList == .work
            let side = WiltedMacLarderSidePane.resolve(
                wide: wide, playing: model.hasCurrentPlayback, workCount: snapshot.workCount,
                hasAttention: !snapshot.active.isEmpty || !snapshot.failures.isEmpty,
                searching: model.isSearchingLarder,
                choice: workRequested ? .work : model.navigationState.larderPane,
                readerOpen: readerOpen)
            let queueIsEmpty = model.larderWaitingEpisodes.isEmpty && model.articles.isEmpty
                && !model.isSearchingLarder
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                if model.queueUI.returnToFeeds {
                    Button {
                        model.queueUI.returnToFeeds = false
                        model.selectedNavigation = .feeds
                    } label: { Label("Back to Feeds", systemImage: "chevron.left") }
                }
                messages
                HStack(alignment: .top, spacing: WiltedTheme.Spacing.xLarge) {
                    if queueIsEmpty {
                        emptyQueue.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        queueColumn(snapshot, wide: wide)
                    }
                    if let side {
                        Divider()
                        sidePane(side, snapshot: snapshot, following: $follows)
                            .frame(width: WiltedMacLarderLayout.workWidth(proxy.size.width, scale: model.textScale))
                    }
                }
            }
            .padding(.horizontal, wide ? WiltedTheme.Spacing.xLarge : WiltedTheme.Spacing.medium)
            .padding(.vertical, WiltedTheme.Spacing.small)
            // The job is already visible. Shrinking the window must not open another popover.
            .onChange(of: wide, initial: true) { _, isWide in
                if wasWide && !isWide && workRequested { model.navigationState.sideList = nil }
                wasWide = isWide
            }
            .onDisappear {
                if wide && model.navigationState.sideList == .work { model.navigationState.sideList = nil }
            }
        }
        .background(WiltedTheme.color(.page, scheme: colorScheme))
        .accessibilityIdentifier("wilted-mac-larder-detail")
        .onChange(of: model.playerSubjectID) { follows = true }
        .focusedSceneValue(\.wiltedLarderSearchFocus, {
            showingSearch = true
            searchFocusAction?()
        })
        .onChange(of: searchFocusAction != nil) { _, ready in
            if ready && showingSearch { searchFocusAction?() }
        }
        .onChange(of: focusedRow) { _, id in
            if let id { model.navigationState.queueFocus = id }
        }
        .confirmationDialog(
            pendingGroupClear.map { "\($0.clearLabel)?" } ?? "",
            isPresented: Binding(get: { pendingGroupClear != nil }, set: { if !$0 { pendingGroupClear = nil } }),
            titleVisibility: .visible, presenting: pendingGroupClear
        ) { section in
            Button(section.clearLabel, role: .destructive) { model.clearLarderGroup(section) }
                .accessibilityIdentifier("wilted-larder-clear-confirm")
            Button("Cancel", role: .cancel) {}
        } message: { section in
            Text(section.clearDetails)
        }
        .alert(
            "Unlink these episodes?",
            isPresented: Binding(get: { unlinkReview != nil }, set: { if !$0 { unlinkReview = nil } }),
            presenting: unlinkReview
        ) { review in
            Button("Unlink", role: .destructive) { Task { await model.unlinkEpisodes(review) } }
            Button("Cancel", role: .cancel) {}
        } message: { review in
            Text(review.summary)
        }
        .sheet(item: $presentedShowSettings) { target in
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("Done") { presentedShowSettings = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("wilted-feed-sheet-done")
                }
                .padding(.horizontal, WiltedTheme.Spacing.large)
                .padding(.top, WiltedTheme.Spacing.small)

                if let subscription = model.subscriptions.first(where: { $0.id == target.feedID }) {
                    WiltedMacShowSettingsView(model: model, board: feedPolicyBoard, subscription: subscription)
                }
            }
        }
    }

    private func queueColumn(_ snapshot: WiltedMacQueuePresentation, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            queueHeader(snapshot, wide: wide)
            if snapshot.nextOutsideFilter, let id = snapshot.nextID {
                HStack {
                    Text("Next outside filter").wiltedFont(.utility)
                    Button("Reveal") { model.revealQueuedItem(id); focusedRow = id }
                }
                .accessibilityIdentifier("wilted-next-outside-filter")
            }
            queueRows(snapshot, scrollAnchor: model.scrollAnchor(for: .larder))
            if wide {
                HStack {
                    Text(model.larderAudioSummary.detailLabel)
                        .accessibilityIdentifier("wilted-larder-audio-total")
                    Spacer()
                    Text("Drag to reorder · ⌥↑ or ⌥↓")
                }
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// The second column. Work alone keeps its list. While something plays,
    /// one native switch chooses Work or the live transcript.
    @ViewBuilder func sidePane(
        _ pane: WiltedMacLarderSidePane, snapshot: WiltedMacQueuePresentation, following: Binding<Bool>
    ) -> some View {
        if !pane.offersSwitch {
            workList(snapshot)
        } else {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                WiltedMacFlowLayout {
                    Picker("Larder side view", selection: Binding(
                        get: { pane.content },
                        set: { choosePane($0) }
                    )) {
                        Text("Work \(snapshot.workCount)").tag(WiltedMacNavigationState.LarderPane.work)
                        Text("Transcript").tag(WiltedMacNavigationState.LarderPane.transcript)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("wilted-larder-side-switch")
                    if pane.mountsTranscript, model.currentTranscript?.isSynchronized == true {
                        Button(following.wrappedValue ? "Pause follow" : "Follow playback") {
                            following.wrappedValue.toggle()
                        }
                        .controlSize(.small)
                        .accessibilityIdentifier("wilted-larder-transcript-follow")
                    }
                }
                if pane.content == .work {
                    workList(snapshot)
                } else if pane.mountsTranscript {
                    WiltedMacTranscriptPanel(model: model, viewportHeight: nil, following: following)
                        .accessibilityIdentifier("wilted-larder-transcript")
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    func choosePane(_ pane: WiltedMacNavigationState.LarderPane) {
        model.navigationState.sideList = nil
        model.navigationState.larderPane = pane
    }

    func presentShowSettings(for feedID: String) {
        presentedShowSettings = LarderShowSettingsPresentation(feedID: feedID)
    }

    var playbackHelp: WiltedMacHelpContent {
        WiltedMacHelpContent(title: "Playback order", text:
            "Playback follows Ready episodes from top to bottom and skips rows that are not ready. Needs preparation has downloaded audio; Not downloaded needs downloading.")
    }

    @ViewBuilder private var emptyQueue: some View {
        ScrollView {
            VStack(spacing: WiltedTheme.Spacing.large) {
                Image(symbol: WiltedMacNavigation.larder.symbolName).font(.system(size: 64)).accessibilityHidden(true)
                Text("Nothing in the queue yet").wiltedFont(.title)
                Text("Keep an episode or add something to listen to.").wiltedFont(.body)
                WiltedMacFlowLayout {
                    Button { model.selectedNavigation = .feeds } label: {
                        Label("New episodes", symbol: WiltedMacNavigation.feeds.symbolName)
                    }.buttonStyle(.borderedProminent)
                    Button { model.presentAddSheet() } label: { Label("Add", systemImage: "plus") }
                }
                Divider()
                WiltedMacFlowLayout {
                    Button("Add article") { model.presentAddSheet() }
                    Button("Import book…") { model.presentAddSheet() }
                }
                lastRefreshed
            }
            .padding(WiltedTheme.Spacing.section)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("wilted-larder-empty")
    }

    @ViewBuilder private var lastRefreshed: some View {
        if model.lastPodcastRefreshAt != nil || model.automaticRefreshProblem != nil {
            WiltedMacLastRefreshedLabel(model: model, identifier: "wilted-larder-last-refreshed")
        }
    }

    /// On the first compact layout pass the previous inline request is still being dismissed.
    func workPopoverBinding(wide: Bool, wasWide: Bool) -> Binding<Bool> {
        Binding(get: { !wide && !wasWide && model.navigationState.sideList == .work },
                set: { model.navigationState.sideList = $0 ? .work : nil })
    }

    private func queueHeader(_ snapshot: WiltedMacQueuePresentation, wide: Bool) -> some View {
        let popover = workPopoverBinding(wide: wide, wasWide: wasWide)
        return VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            HStack(spacing: WiltedTheme.Spacing.small) {
                let group = model.larderFilter ?? .playable
                Text(group.displayName).wiltedFont(.title).fixedSize().accessibilityAddTraits(.isHeader)
                if wide {
                    let count = snapshot.primarySections(filter: group).reduce(0) { $0 + $1.items.count }
                    Text("\(count)").wiltedFont(.utility).monospacedDigit()
                }
                WiltedMacEpisodeListSortControls(label: "Larder", identifierPrefix: "wilted-larder",
                                                  sort: $model.larderSort, direction: $model.larderSortDirection)
                Spacer(minLength: 0)
                if !wide {
                    Button("Work \(snapshot.workCount)") { popover.wrappedValue.toggle() }
                        .accessibilityIdentifier("wilted-queue-work")
                        .popover(isPresented: popover) { workPopover(snapshot) }
                    Button { showingSearch.toggle() } label: { Image(systemName: "magnifyingglass") }
                        .help("Search Larder (⌘F)").accessibilityLabel("Search Larder")
                }
                Button { showingFilters.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                    .help("Group, filter, or manage this list")
                    .accessibilityLabel("Group and filter Larder")
                    .accessibilityIdentifier("wilted-larder-filters")
                    .popover(isPresented: $showingFilters) { filterPopover(snapshot) }
                if wide { searchField.frame(width: WiltedTheme.scaled(205, scale: model.textScale)) }
            }
            if !wide && (showingSearch || model.isSearchingLarder) { searchField }
        }
    }

    func workPopover(_ snapshot: WiltedMacQueuePresentation) -> some View {
        workList(snapshot)
            .padding(WiltedTheme.Spacing.medium)
            .frame(width: WiltedTheme.scaled(384, scale: model.textScale), height: 400)
    }

    func filterPopover(_ snapshot: WiltedMacQueuePresentation) -> some View {
        let group = model.larderFilter ?? .playable
        return VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            groupingMenu
            kindMenu
            filterBar(snapshot, colorScheme: colorScheme)
            if let section = snapshot.primarySections(filter: group).first, section.statusGroup == group {
                groupActions(group, section: section)
            }
            lastRefreshed
        }
        .padding(WiltedTheme.Spacing.large)
        .frame(width: WiltedTheme.scaled(392, scale: model.textScale))
    }

    private var searchField: some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
            Text("Search").wiltedFont(.utility).fixedSize()
            WiltedMacLarderSearchField(query: $model.librarySearchQuery) { searchFocusAction = $0 }
        }
        .frame(height: WiltedTheme.scaled(28, scale: model.textScale))
    }

    private var groupingMenu: some View {
        Picker("Group by", selection: $model.larderGrouping) {
            ForEach(WiltedMacLarderGrouping.allCases) { Text($0.rawValue).tag($0) }
        }
        .accessibilityIdentifier("wilted-larder-grouping")
    }

    /// The kind filter: everything, or only podcasts, articles or audiobooks. It narrows the one
    /// grouped list and never reorders what plays.
    private var kindMenu: some View {
        Menu {
            ForEach(WiltedMacLarderKind.allCases) { option in
                Button {
                    model.larderKind = option
                } label: {
                    if model.larderKind == option {
                        Label(option.rawValue, systemImage: "checkmark")
                    } else {
                        Text(option.rawValue)
                    }
                }
            }
        } label: {
            Label("Show: \(model.larderKind.rawValue)", systemImage: "line.3.horizontal.decrease")
                .wiltedFont(.utility)
        }
        .menuStyle(.button)
        .controlSize(.regular)
        .accessibilityLabel("Show in Larder: \(model.larderKind.rawValue)")
        .accessibilityIdentifier("wilted-larder-kind")
    }

    @ViewBuilder private var messages: some View {
            // One operation message for the whole list: reorder, download,
            // preparation and completion all report where the owner is
            // looking, never once per row. Undo is the window's toast.
            if model.podcastOperationMessage != nil {
                WiltedMacPodcastOperationMessage(model: model)
            } else if model.cloudCatalogMessage == WiltedMacCloudCatalogStatus.checkingSavedMedia {
                HStack(spacing: WiltedTheme.Spacing.small) {
                    WiltedLoadingMotif(size: .compact)
                    Text(WiltedMacCloudCatalogStatus.checkingSavedMedia)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(WiltedMacCloudCatalogStatus.checkingSavedMedia)
                .accessibilityValue("In progress")
                .accessibilityIdentifier("wilted-cloud-larder-message")
            } else if let message = model.cloudOperationMessage ?? model.cloudCatalogMessage {
                HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.small) {
                    Text(message)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: WiltedTheme.Spacing.xSmall)
                    if model.cloudAuthorityScope != nil,
                       (model.cloudCatalogMessage != nil
                        || model.cloudOperationMessage?.hasPrefix("Saved on this Mac.") == true
                        || model.cloudOperationMessage?.hasPrefix("Cloud actions stay saved") == true) {
                        Button("Retry cloud sync") {
                            Task { await model.refreshCloudLarder() }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("wilted-cloud-larder-retry")
                    }
                }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("wilted-cloud-larder-message")
            } else {
                WiltedMacPodcastOperationMessage(model: model)
            }
            WiltedMacLarderArticlePreparationRow(model: model)
    }
}

private struct LarderShowSettingsPresentation: Identifiable {
    let feedID: String
    var id: String { feedID }
}

/// The active Larder window supplies its own search focus action to the native Find command.
private struct WiltedMacLarderSearchFocusKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var wiltedLarderSearchFocus: (() -> Void)? {
        get { self[WiltedMacLarderSearchFocusKey.self] }
        set { self[WiltedMacLarderSearchFocusKey.self] = newValue }
    }
}
