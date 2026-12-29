import AppKit
import SwiftUI
import WiltedDomain

// MARK: - Feeds

enum WiltedMacFeedHistoryAccessibilityID {
    static func restoreSkipped(_ episodeID: String) -> String { "wilted-feeds-restore-skipped-\(episodeID)" }
    static func restoreRemoved(_ episodeID: String) -> String { "wilted-feeds-restore-removed-\(episodeID)" }
}

/// Feed upkeep on one page: what arrived, and what the app does with each
/// followed feed -- refresh it, hide it, or drop it. Following a new show is
/// the Add sheet's job, opened from the toolbar.
struct WiltedMacFeedsView: View {
    @Bindable private var model: WiltedMacModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.wiltedTextScale) private var textScale
    @AppStorage("wilted.mac.episode-list.feeds.sort")
    private var inboxSortRawValue: String = WiltedMacLarderSort.age.rawValue
    @AppStorage("wilted.mac.episode-list.feeds.direction")
    private var inboxDirectionRawValue: String = WiltedMacLarderSortDirection.ascending.rawValue
    @AppStorage(WiltedMacEpisodeLabelPreference.key)
    private var showsEpisodeLabels = true
    private var selectedFeedEpisodeIDs: Set<String> {
        get { model.navigationState.selectedFeedEpisodeIDs }
        nonmutating set { model.navigationState.selectedFeedEpisodeIDs = newValue }
    }
    @State private var feedRemoval = WiltedMacRemovalFlow()
    @State private var feedRenameInteraction = WiltedMacFeedRenameInteraction()
    @FocusState private var focusedFeedID: String?
    @FocusState private var decisionFocus: String?
    @State private var presentedSheet: Sheet?
    @State private var policyBoard: WiltedMacFeedPolicyBoard
    @State private var collapsedFeedSections: Set<WiltedMacFeedSection.Kind> = []

    private enum Sheet: Identifiable {
        case showSettings(String)
        case history

        var id: String {
            switch self {
            case let .showSettings(feedID): "show-settings-\(feedID)"
            case .history: "history"
            }
        }
    }

    private var inboxSort: Binding<WiltedMacLarderSort> {
        Binding(
            get: { WiltedMacEpisodeListOrder.restoredSort(from: inboxSortRawValue) },
            set: { inboxSortRawValue = $0.canonical.rawValue }
        )
    }

    private var inboxDirection: Binding<WiltedMacLarderSortDirection> {
        Binding(
            get: {
                WiltedMacEpisodeListOrder.restoredDirection(from: inboxSortRawValue, direction: inboxDirectionRawValue)
            },
            set: { inboxDirectionRawValue = $0.rawValue }
        )
    }

    /// The root passes its window-long board, which the details sheet and rules editor share.
    /// A board built here serves only headless tests that render Feeds on its own.
    init(model: WiltedMacModel, policyBoard: WiltedMacFeedPolicyBoard? = nil) {
        _model = Bindable(model)
        _policyBoard = State(initialValue: policyBoard ?? WiltedMacFeedPolicyBoard(model: model))
        let legacy = WiltedMacEpisodeListOrder.legacyFeedsOrdering(model.feedsSort)
        _inboxSortRawValue = AppStorage(
            wrappedValue: legacy.sort.rawValue,
            "wilted.mac.episode-list.feeds.sort",
            store: model.preferences
        )
        _inboxDirectionRawValue = AppStorage(
            wrappedValue: legacy.direction.rawValue,
            "wilted.mac.episode-list.feeds.direction",
            store: model.preferences
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= WiltedMacShellLayout.sidePaneMinimumWidth(scale: textScale)
            let rows = model.keptRows
            let show = Binding(get: { model.navigationState.sideList == .kept },
                               set: { model.navigationState.sideList = $0 ? .kept : nil })
            HStack(spacing: 0) {
                decisions(showKept: wide ? nil : show)
                if wide {
                    Divider()
                    WiltedMacJustKept(model: model, rows: rows)
                        .frame(width: proxy.size.width * 0.37)
                }
            }
        }
        .background(WiltedTheme.color(.page, scheme: colorScheme))
        .onChange(of: decisionFocus) { _, value in
            if let value { model.navigationState.lastFeedFocus = value }
        }
    }

    private func decisions(showKept: Binding<Bool>?) -> some View {
        let candidates = model.feedsEpisodeCandidates
        let count = candidates.count + model.feedsOfferedArticles.count
        return ScrollView {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                HStack(spacing: WiltedTheme.Spacing.small) {
                    Text(count == 0 ? WiltedScreenCopy.feeds : "New episodes")
                        .wiltedFont(.title)
                        .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                        .accessibilityAddTraits(.isHeader)
                    if count > 0 {
                        Text("\(count)").wiltedFont(.utility)
                            .accessibilityIdentifier("wilted-feeds-count")
                    }
                    Spacer(minLength: 0)
                    refreshHeader.fixedSize().id("feeds-refresh")
                    if let showKept {
                        Button("Just kept \(model.keptRows.count)") { showKept.wrappedValue.toggle() }
                            .fixedSize()
                            .popover(isPresented: showKept) {
                                WiltedMacJustKept(model: model, rows: model.keptRows)
                                    .frame(width: WiltedTheme.scaled(370, scale: textScale), height: 362)
                            }
                    }
                }
                .frame(minHeight: WiltedTheme.scaled(32, scale: textScale))
                .id("destination-top")
                let refreshing = model.isRefreshingPodcasts || model.automaticFeedRefreshInFlight
                WiltedMacLastRefreshedLabel(model: model, identifier: "wilted-podcast-last-updated")
                    .opacity(refreshing ? 0 : 1)
                    .accessibilityHidden(refreshing)
                    .allowsHitTesting(!refreshing)
                inbox(candidates).id("feeds-inbox")
                // A multiline result must not move the next pair of decision buttons.
                if model.podcastOperationMessage != nil { WiltedMacPodcastOperationMessage(model: model) }
                feedManagement.id("feeds-subscriptions")
                WiltedMacLinkedEpisodesSection(model: model).id("feeds-linked-episodes")
                restorableEpisodes.id("feeds-off-list")
            }
            .scrollTargetLayout()
            .padding(WiltedTheme.Spacing.medium)
        }
        .scrollPosition(id: model.scrollAnchor(for: .feeds), anchor: .top)
        .accessibilityIdentifier("wilted-mac-feeds-detail")
        .sheet(item: $presentedSheet) { sheet in
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("Done") { presentedSheet = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("wilted-feed-sheet-done")
                }
                .padding(.horizontal, WiltedTheme.Spacing.large)
                .padding(.top, WiltedTheme.Spacing.small)

                switch sheet {
                case let .showSettings(feedID):
                    if let subscription = model.subscriptions.first(where: { $0.id == feedID }) {
                        WiltedMacShowSettingsView(model: model, board: policyBoard, subscription: subscription)
                    }
                case .history:
                    WiltedMacFeedHistoryView(model: model)
                }
            }
        }
    }

    /// The count keeps the established Off the list entry point while the
    /// history page handles search, filtering, paging, and Restore.
    @ViewBuilder private var restorableEpisodes: some View {
        if !model.skippedFeedEpisodes.isEmpty || !model.dismissedEpisodes.isEmpty {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                Button { presentedSheet = .history } label: {
                    HStack {
                        Label("Off the list", systemImage: "clock.arrow.circlepath")
                            .wiltedFont(.title)
                        Spacer()
                        Text("\(model.skippedFeedEpisodes.count + model.dismissedEpisodes.count)")
                            .wiltedFont(.utility)
                    }
                    .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                    .contentShape(Rectangle())
                }
                .wiltedTextLink(.symbol("chevron.right"))
                .accessibilityLabel("Off the list, \(model.skippedFeedEpisodes.count + model.dismissedEpisodes.count) episodes. Open history")
                .accessibilityIdentifier("wilted-feeds-off-list-toggle")
            }
        }
    }

    /// The inbox: every episode that arrived and is not waiting yet.
    ///
    /// Feeds asks one question, so a row carries one answer each -- Keep or
    /// Skip -- and nothing else. The download, the preparation and the play
    /// all belong to the Larder, where the episode waits once kept.
    @ViewBuilder private func inbox(_ candidates: [WiltedMacEpisode]) -> some View {
        let visible = WiltedMacEpisodeListOrder.ordered(
            candidates,
            key: { WiltedMacEpisodeListOrder.key(for: $0) },
            sort: inboxSort.wrappedValue,
            direction: inboxDirection.wrappedValue
        )
        let visibleIDs = Set(visible.map(\.id))
        let selected = visible.filter { selectedFeedEpisodeIDs.contains($0.id) }
        let waitingIDs = policyBoard.waitingEpisodeIDs.intersection(visibleIDs)
        let articles = model.feedsOfferedArticles
        let labelsByID = showsEpisodeLabels ? model.feedEpisodeLabelsByID : [:]
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            if visible.isEmpty && articles.isEmpty {
                Text("No new episodes.")
                    .wiltedFont(.body)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-feeds-empty")
            } else {
                // Sorting and actions share one line. Selecting another episode
                // must never move the next Keep or Skip target under the pointer.
                HStack(spacing: WiltedTheme.Spacing.small) {
                    if !visible.isEmpty {
                        WiltedMacFeedsSelectionControl(
                            state: selected.isEmpty ? .off : (selected.count == visible.count ? .on : .mixed),
                            identifier: "wilted-feeds-select-all"
                        ) {
                            selectedFeedEpisodeIDs = selected.count == visible.count ? [] : visibleIDs
                        }
                        .fixedSize()
                    }
                    Spacer(minLength: 0)
                    if selected.isEmpty {
                        WiltedMacEpisodeListSortControls(
                            label: "Feeds", identifierPrefix: "wilted-feeds",
                            sort: inboxSort, direction: inboxDirection
                        )
                        .fixedSize()
                        Toggle("Labels", isOn: $showsEpisodeLabels)
                            .accessibilityLabel("Show episode labels")
                            .toggleStyle(.switch)
                            .help("Suggestions only. Labels never change Keep, Skip, or feed rules.")
                            .accessibilityIdentifier("wilted-feeds-episode-labels-toggle")
                    } else {
                        Text("\(selected.count) selected")
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        Button("Keep selected") { model.decideFeedEpisodes(.keep, episodes: selected) }
                            .disabled(selected.isEmpty || selected.contains { model.pendingFeedDecisionIDs.contains($0.id) })
                            .accessibilityIdentifier("wilted-feeds-keep-selected")
                        Button("Skip selected") { model.decideFeedEpisodes(.skip, episodes: selected, offerUndo: true) }
                            .disabled(selected.isEmpty || selected.contains { model.pendingFeedDecisionIDs.contains($0.id) })
                            .accessibilityIdentifier("wilted-feeds-skip-selected")
                    }
                }
                .frame(minHeight: WiltedTheme.scaled(28, scale: textScale))
            }
            if !visible.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, episode in
                        if index > 0 { Divider() }
                        WiltedMacFeedsEpisodeRow(
                            model: model, episode: episode,
                            labels: labelsByID[episode.id] ?? [],
                            isSelected: selectedFeedEpisodeIDs.contains(episode.id),
                            isWaitingForSpace: waitingIDs.contains(episode.id),
                            position: index + 1, count: visible.count,
                            setSelected: { selected in
                                if selected { selectedFeedEpisodeIDs.insert(episode.id) }
                                else { selectedFeedEpisodeIDs.remove(episode.id) }
                            }
                        )
                        .focusable()
                        .focused($decisionFocus, equals: episode.id)
                        .onKeyPress(.return) { model.keepEpisode(episode); return .handled }
                        .id("decision-row-\(episode.id)")
                    }
                }
                .wiltedCard(colorScheme)
                // Deliberately bare, like the Larder's group cards. An
                // accessibility identifier here publishes the card as a
                // container element, and a container placed directly around
                // rows that are themselves `.contain` hoists their children
                // into it -- the per-row `wilted-feeds-row-` identifiers then
                // never reach the tree. Dropping `.contain` alone was not
                // enough; the identifier creates the container on its own.
                if !waitingIDs.isEmpty {
                    // Said once for the whole list; each waiting row carries its own tag.
                    Text("Wilted never removes an existing, playing or part-heard episode to make room.")
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-feeds-waiting-note")
                }
            }
            // Posts of followed article feeds that no rule or policy decided: the same Keep and Skip.
            if !articles.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(articles.enumerated()), id: \.element.id) { index, article in
                        if index > 0 { Divider() }
                        WiltedMacFeedsArticleRow(model: model, article: article)
                    }
                }
                .wiltedCard(colorScheme)
            }
        }
        .onAppear {
            if let id = model.navigationState.lastFeedFocus, visibleIDs.contains(id) { decisionFocus = id }
        }
        .onChange(of: visible.map(\.id)) { previous, current in
            let pending = model.pendingFeedDecisionIDs
            selectedFeedEpisodeIDs.formIntersection(Set(current).union(pending))
            // Only a disappearing decision moves focus. Restored failures,
            // refreshes and newly arrived receipts never steal Retry focus.
            let anchor = decisionFocus ?? model.navigationState.lastFeedFocus
            guard let index = previous.firstIndex(where: { pending.contains($0) }),
                  anchor.map({ pending.contains($0) || !current.contains($0) }) ?? true else { return }
            decisionFocus = current.isEmpty ? nil : current[min(index, current.count - 1)]
            model.navigationState.lastFeedFocus = decisionFocus
        }
    }

    /// Feeds owns its refresh action at the page header, ahead of either list.
    /// The same location remains live while network work is in flight.
    private var refreshHeader: some View {
        HStack(spacing: WiltedTheme.Spacing.medium) {
            if model.isRefreshingPodcasts || model.automaticFeedRefreshInFlight {
                ProgressView().controlSize(.small).accessibilityIdentifier("wilted-podcast-refresh-progress")
                Text("Refreshing")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                // Cancel stops a manual refresh only; Settings stops an automatic pass.
                if model.isRefreshingPodcasts {
                    Button("Cancel") { model.cancelPodcastRefresh() }
                        .accessibilityIdentifier("wilted-podcast-refresh-cancel")
                }
            } else {
                Button { model.refreshPodcastFeeds() } label: {
                    HStack(spacing: WiltedTheme.Spacing.small) {
                        Image("feed-refresh-circular-arrow")
                            .renderingMode(.template)
                            .resizable()
                            .frame(width: 20, height: 20)
                            .foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                            .accessibilityHidden(true)
                        Text("Refresh")
                    }
                }
                    .accessibilityIdentifier("wilted-podcast-refresh")
            }
        }
    }

    /// The single refresh and Keep explanation belongs to Subscriptions.
    var refreshHelp: WiltedMacHelpContent {
        WiltedMacHelpContent(title: "Subscriptions", text: WiltedScreenCopy.feedsPolicy)
    }

    private var feedManagement: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
            HStack {
                Text("Subscriptions")
                    .wiltedFont(.title)
                    .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                WiltedMacHelpButton(content: refreshHelp, identifier: "wilted-podcast-feeds-policy")
                if isLoadingFeedSettings {
                    WiltedLoadingMotif(size: .compact, label: "Loading feed settings")
                        .accessibilityIdentifier("wilted-feed-settings-loading")
                }
                Spacer()
            }
            if model.withheldPodcastEpisodeCount > 0 {
                Text(model.withheldPodcastEpisodeCount == 1
                     ? "1 older episode stayed in its feed."
                     : "\(model.withheldPodcastEpisodeCount) older episodes stayed in their feeds.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-podcast-feeds-withheld")
            }
            if model.subscriptions.isEmpty {
                Text(WiltedScreenCopy.feedsEmptyDetail)
                    .wiltedFont(.body)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityIdentifier("wilted-podcast-feeds-empty")
            } else {
                ForEach(WiltedMacFeedSection.sections(model.subscriptions, isNews: policyBoard.isNews)) { section in
                    WiltedMacFeedSectionHeader(section: section, isExpanded: Binding(
                        get: { !collapsedFeedSections.contains(section.kind) },
                        set: { open in
                            if open { collapsedFeedSections.remove(section.kind) } else { collapsedFeedSections.insert(section.kind) }
                        }))
                    if !collapsedFeedSections.contains(section.kind) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(section.subscriptions.enumerated()), id: \.element.id) { index, subscription in
                                if index > 0 { Divider() }
                                feedRow(subscription)
                            }
                        }
                    }
                }
            }
            if let message = policyBoard.loadFailureMessage {
                HStack(alignment: .firstTextBaseline, spacing: WiltedTheme.Spacing.small) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .wiltedFont(.utility)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("wilted-feed-capacity-error")
                    Spacer(minLength: WiltedTheme.Spacing.small)
                    Button("Retry") { Task { await policyBoard.retryReload() } }
                        .disabled(!policyBoard.canRetry)
                        .accessibilityIdentifier("wilted-feed-capacity-retry")
                }
            }
            WiltedMacRemovalStatusLine(flow: feedRemoval, model: model)
        }
        .wiltedRemovalConfirmation(feedRemoval, model: model)
        .wiltedCard(colorScheme)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(WiltedScreenCopy.feedsIdentifier)
        // The window's board keeps each feed's stored policy across visits and starts its
        // background refresh when subscriptions exist, including subscription-list changes.
    }

    private var isLoadingFeedSettings: Bool {
        guard !model.subscriptions.isEmpty, policyBoard.loadFailureMessage == nil else { return false }
        return policyBoard.isLoading
    }

    /// What one feed currently contributes, in words rather than a bare count,
    /// because "1 episodes" in a shipping window reads as a defect.
    /// One feed's row.
    ///
    /// The text column claims the remaining width with a frame rather than a
    /// `Spacer`, and the row aligns on centers rather than the first text
    /// baseline. Both matter: pairing a baseline-aligned `HStack` with a
    /// `Spacer` around a truncating `Text` column made `NSHostingView` layout
    /// stop converging, which hung the pixel-snapshot render indefinitely
    /// rather than failing.
    ///
    /// Internal rather than private so the rendered large-text check can host
    /// the shipping row itself instead of a test-only copy of it.
    func feedRow(_ subscription: WiltedMacSubscription) -> some View {
        HStack(spacing: WiltedTheme.Spacing.medium) {
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                if let draft = feedRenameInteraction.drafts[subscription.id] {
                    TextField("Feed name", text: Binding(
                        get: { feedRenameInteraction.drafts[subscription.id]?.text ?? draft.text },
                        set: { feedRenameInteraction.update(subscription.id, text: $0) }
                    ))
                        .wiltedFont(.body)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedFeedID, equals: subscription.id)
                        .onAppear { focusedFeedID = subscription.id }
                        .onSubmit { submitFeedName(subscription) }
                        .onExitCommand { cancelFeedName(subscription.id) }
                        .accessibilityLabel("Name for \(subscription.publisherTitle ?? subscription.title)")
                        .accessibilityIdentifier("wilted-podcast-feed-name-editor-\(subscription.id)")
                    if let error = draft.error {
                        Text(error).wiltedFont(.utility).foregroundStyle(.red)
                    }
                } else {
                    HStack(spacing: WiltedTheme.Spacing.small) {
                        Button { presentedSheet = .showSettings(subscription.id) } label: {
                            Text(subscription.title)
                                .wiltedFont(.body)
                                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .wiltedTextLink(.symbol("info.circle"))
                        .layoutPriority(1)
                        .help("Show settings")
                        .accessibilityLabel("Settings for \(subscription.title)")
                        .accessibilityIdentifier("wilted-podcast-feed-name-\(subscription.id)")
                        Button { beginFeedName(subscription) } label: {
                            Image(systemName: "pencil")
                                .accessibilityHidden(true)
                                .frame(minWidth: 24, minHeight: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .help("Rename feed")
                        .disabled(model.isFeedWritePending(subscription.id))
                        .accessibilityLabel("Rename \(subscription.title)")
                        .accessibilityIdentifier("wilted-podcast-feed-rename-\(subscription.id)")
                    }
                }
                WiltedMacFeedCapacityLabel(board: policyBoard, subscription: subscription)
                if let status = model.feedRowStatus(subscription.id) {
                    Text(status)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityIdentifier("wilted-podcast-feed-status-\(subscription.id)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("Show episodes", isOn: Binding(
                get: { subscription.enabled },
                set: { model.setSubscription(subscription, enabled: $0) }
            ))
            .labelsHidden()
            .disabled(model.isFeedWritePending(subscription.id))
            .accessibilityLabel("Show episodes from \(subscription.title)")
            .accessibilityIdentifier("wilted-podcast-feed-enabled-\(subscription.id)")
            Button { feedRemoval.request(.feed(subscription)) } label: {
                Image(systemName: "trash")
            }
            .help("Unsubscribe")
            .accessibilityLabel("Unsubscribe from \(subscription.title)")
            .disabled(feedRemoval.isSaving || model.isFeedWritePending(subscription.id))
            .accessibilityIdentifier("wilted-podcast-feed-unsubscribe-\(subscription.id)")
        }
        .padding(.vertical, WiltedTheme.Spacing.small)
        // Subscribing to a feed already followed adds nothing, so the answer is
        // the existing row rather than an error the listener cannot act on.
        .background(
            model.selectedPodcastFeedID == subscription.id
                ? WiltedTheme.color(.wiltedLeaf, scheme: colorScheme).opacity(0.12)
                : Color.clear,
            in: RoundedRectangle(cornerRadius: WiltedTheme.Radius.control)
        )
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(model.selectedPodcastFeedID == subscription.id ? [.isSelected] : [])
        .accessibilityIdentifier("wilted-podcast-feed-row-\(subscription.id)")
    }

    @MainActor private func beginFeedName(_ subscription: WiltedMacSubscription) {
        feedRenameInteraction.begin(subscription)
        focusedFeedID = subscription.id
    }

    @MainActor private func cancelFeedName(_ feedID: String) {
        guard feedRenameInteraction.drafts[feedID] != nil else { return }
        feedRenameInteraction.cancel(feedID)
        if focusedFeedID == feedID { focusedFeedID = nil }
    }

    @MainActor private func submitFeedName(_ subscription: WiltedMacSubscription) {
        guard let submittedName = feedRenameInteraction.submit(subscription.id) else { return }
        focusedFeedID = nil
        Task {
            do {
                try await model.renameSubscription(subscription, to: submittedName)
            } catch {
                feedRenameInteraction.restoreFailure(
                    subscription, text: submittedName,
                    error: "\(subscription.title) could not be renamed. Try again."
                )
                focusedFeedID = subscription.id
            }
        }
    }

}

/// One inbox row. The buttons are the enum, in declaration order, so the row
/// cannot grow a third action without changing the one list the tests read.
/// Its title opens the episode's show notes, so the listener can decide based
/// on what the episode is about.
