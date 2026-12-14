import SwiftUI
import WiltedDomain
import WiltedLibrary

/// The iPhone Larder: episodes the Mac has prepared, in the shared play order. Builds the
/// production CloudKit environment unless a test or preview injects a model.
struct LibraryRoot: View {
    private let runtime: LibraryRuntime
    @StateObject private var model: LibraryAppModel
    @StateObject private var player: LibraryPlayer
    @StateObject private var settings: LibrarySettingsStore
    @State private var isPlayerPresented = false
    @State private var isSettingsPresented = false
    @State private var isAddPresented = false
    @State private var isOnboardingPresented = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    init(model: LibraryAppModel? = nil, player: LibraryPlayer? = nil, settings: LibrarySettingsStore? = nil) {
        // The default launch shares the process-wide runtime with CarPlay and Siri; injected objects
        // (tests, previews) get a private one.
        let runtime = (model == nil && player == nil && settings == nil)
            ? LibraryRuntime.shared
            : LibraryRuntime(
                model: model ?? LibraryEnvironment.makeModel(), player: player ?? LibraryPlayer.live(),
                settings: settings ?? LibrarySettingsStore())
        self.runtime = runtime
        _settings = StateObject(wrappedValue: runtime.settings)
        _model = StateObject(wrappedValue: runtime.model)
        _player = StateObject(wrappedValue: runtime.player)
    }

    private var readyLibrary: some View {
        NavigationStack {
            LibraryListView(
                model: model, playingID: player.status == .playing ? player.item?.entryID : nil,
                onPlay: { row in Task { await model.playCached(row) } }, player: player,
                defaultSpeed: settings.defaultSpeed,
                sort: settings.listSort, group: settings.listGroup,
                onOrganize: { sort, group in settings.listSort = sort; settings.listGroup = group })
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { isSettingsPresented = true } label: { Label("Settings", systemImage: "gearshape") }
                            .frame(minWidth: WiltedTheme.Spacing.minimumTouchTarget, minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                            .accessibilityIdentifier("wilted-library-settings-button")
                    }
                    // Add sits in the root's bar, beside the list's own Sort and Filter menus.
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { isAddPresented = true } label: { Label("Add", systemImage: "plus") }
                            .frame(minWidth: WiltedTheme.Spacing.minimumTouchTarget, minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                            .accessibilityIdentifier("wilted-library-add-button")
                    }
                }
        }
    }

    var body: some View {
        Group {
            if !model.larderReady {
                VStack(spacing: WiltedTheme.Spacing.medium) {
                    WiltedLoadingMotif()
                    Text("Opening your larder…").wiltedFont(.body)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(WiltedLoadingMotifGeometry.surface(colorScheme))
                .accessibilityIdentifier("wilted-library-startup-loading")
            } else {
                readyLibrary
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if LibraryContinueBanner.isVisible(model) { LibraryContinueBanner(model: model) }
                if player.item != nil || player.status != .idle || model.playbackCommand != nil {
                    LibraryMiniPlayer(
                        player: player, onExpand: { isPlayerPresented = true }, command: model.playbackCommand,
                        onRetry: { Task { await model.retryFailedStart() } })
                }
            }
        }
        .sheet(isPresented: $isPlayerPresented) {
            LibraryPlayerView(
                player: player, model: model, onClose: { isPlayerPresented = false }, command: model.playbackCommand,
                onRetry: { Task { await model.retryFailedStart() } })
                .environment(\.wiltedTextScale, settings.textScale)
                .environment(\.wiltedReadingFont, settings.readingFont)
                .environment(\.wiltedContrast, settings.contrast)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $isAddPresented) {
            LibraryAddSheet(model: model) { isAddPresented = false }
                .environment(\.wiltedTextScale, settings.textScale)
                .environment(\.wiltedReadingFont, settings.readingFont)
                .environment(\.wiltedContrast, settings.contrast)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $isSettingsPresented) {
            LibrarySettingsView(
                settings: settings, model: model, playingID: player.item?.entryID,
                onDone: { isSettingsPresented = false })
                .environment(\.wiltedTextScale, settings.textScale)
                .environment(\.wiltedReadingFont, settings.readingFont)
                .environment(\.wiltedContrast, settings.contrast)
                .presentationDetents([.large])
        }
        .sheet(isPresented: $isOnboardingPresented) {
            LibraryDirectDownloadOnboarding(
                settings: settings, model: model,
                onContinue: { isOnboardingPresented = false })
                .environment(\.wiltedTextScale, settings.textScale)
                .environment(\.wiltedReadingFont, settings.readingFont)
                .environment(\.wiltedContrast, settings.contrast)
                .presentationDetents([.large])
                .interactiveDismissDisabled()
        }
        .tint(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
        .environment(\.wiltedTextScale, settings.textScale)
        .environment(\.wiltedReadingFont, settings.readingFont)
        .environment(\.wiltedContrast, settings.contrast)
        .background {
            LibraryContrastTraitOverride(preference: settings.contrast)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task { await runtime.start() }
        .task { SiriAuthorization.requestIfNeeded() }
        .task {
            if settings.needsDirectDownloadsOnboarding {
                isOnboardingPresented = true
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // Coming forward starts the phone's sync tick; its round also fetches the device records
            // behind "Continue from Mac". At launch the first sync runs it, so this only notes the scene.
            if phase == .active { Task { await model.sceneBecameActive() } }
            if phase == .background { Task { await model.sceneEnteredBackground() } }
        }
    }
}

struct LibraryShowSettingsRoute: Hashable {
    let showID: ItemID
}

struct LibraryListView: View {
    @ObservedObject var model: LibraryAppModel
    @Environment(\.colorScheme) private var colorScheme
    /// The episode whose detail is open.
    @State private var opened: ItemID?
    /// A swipe choice waiting for a yes (Remove from Larder, Mark completed).
    @State private var confirming: LibrarySwipe.Confirmation?
    /// Whether the Larder's bottom Headlines disclosure is open. Owned here so a pull to refresh or a
    /// trip into the archive and back keeps the reader's choice; a fresh Larder always starts closed.
    @State private var headlinesExpanded = false

    /// The entry the player is playing right now; its row offers Pause instead of Play.
    var playingID: ItemID?
    /// Starts a row's cached audio; nil hides the Play button (previews).
    var onPlay: ((LibraryRow) -> Void)?
    /// Lets the episode detail's transcript follow playback.
    var player: LibraryPlayer?
    var defaultSpeed: Double = 1.25
    /// How the list is laid out; display only, playback keeps the play order.
    var sort: LibrarySortOption = .playOrder
    var group: LibraryGroupOption = .none
    /// Changes the layout; nil hides the Sort and Group menu (previews).
    var onOrganize: ((LibrarySortOption, LibraryGroupOption) -> Void)?

    var body: some View {
        let rows = model.visibleRows
        let progress = model.logicalProgress
        let finished = model.logicalFinished
        let sections = LibraryListing.organize(rows, sort: sort, group: group)
        List {
            if let completion = model.completionRestoreTarget {
                Section {
                    Button("Restore completion") { restoreCompletion(completion) }
                        .disabled(model.pendingDecision(for: completion) != nil)
                        .accessibilityIdentifier("wilted-library-undo-completion")
                }
            }
            if let banner = model.syncBanner {
                Section {
                    LibrarySyncBannerView(banner: banner) { Task { await model.recoverFromAccountChange() } }
                }
            }
            LibraryCloudStatusSection(state: model.cloudState, suppressed: model.syncBanner != nil)
            if model.showsMacLinkNotice {
                Section { LibraryMacLinkNotice(deviceKind: model.deviceKind) }
            }
            if let player {
                Section {
                    NavigationLink {
                        LibraryNotebookView(model: model, player: player)
                    } label: {
                        Label("Notebook", systemImage: "bookmark")
                            .frame(maxWidth: .infinity, minHeight: WiltedTheme.Spacing.minimumTouchTarget, alignment: .leading)
                    }
                    .accessibilityIdentifier("wilted-library-notebook-button")
                }
            }
            LibraryNewEpisodesSection(model: model)
            if rows.isEmpty {
                emptyState
            } else {
                if let note = LibraryToolbar.orderNote(sort: sort) {
                    Section {
                        Text(note)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                            .accessibilityIdentifier("wilted-library-order-note")
                    }
                }
                ForEach(sections) { section in
                    Section {
                        ForEach(section.rows) { row in episodeRow(row, showsShowName: section.namesShowInRows, progress: progress[row.id], finished: finished) }
                    } header: {
                        sectionHeader(section, total: rows.count)
                    }
                }
                if let hint = swipeHint(for: rows) {
                    Section {
                        Text(hint)
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                            .accessibilityIdentifier("wilted-library-swipe-hint")
                            .listRowBackground(Color.clear)
                    }
                }
            }
            // The Larder ends with its headline cards folded behind one bottom disclosure row.
            LibraryStoryCardsSection(state: model.headlinePhoneState, model: model, isExpanded: $headlinesExpanded)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(WiltedTheme.color(.page, scheme: colorScheme))
        .overlay { LibraryWatermark() }
        .refreshable { await model.pullToRefresh() }
        .searchable(text: $model.searchText, prompt: "Search episodes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: WiltedTheme.Spacing.small) {
                    Image(.larder).foregroundStyle(WiltedTheme.color(.wiltedLeaf, scheme: colorScheme))
                    Text(WiltedScreenCopy.library)
                }
                .wiltedFont(.title)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("wilted-library-navigation-title")
                .accessibilityAddTraits(.isHeader)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if onOrganize != nil { organizeMenu }
                filterMenu
            }
        }
        .confirmationDialog(
            confirming?.title ?? "", isPresented: isConfirming,
            titleVisibility: .visible, presenting: confirming
        ) { question in
            Button(question.confirmLabel, role: question.isDestructive ? .destructive : nil) { confirmSwipe(question) }
            Button("Cancel", role: .cancel) { model.journal?.note("confirmation-cancelled \(question.journalFields) method=swipeConfirmation") }
        } message: { question in
            Text(question.message)
        }
        .navigationDestination(item: $opened) { id in
            LibraryEpisodeDetailView(
                model: model, entryID: id, playingID: playingID, onPlay: onPlay,
                player: player, defaultSpeed: defaultSpeed)
        }
        .navigationDestination(for: LibraryShowSettingsRoute.self) { route in
            if let source = model.decisionContent.sources[route.showID], source.kind == .podcastFeed {
                LibraryShowSettingsView(model: model, source: source, defaultSpeed: defaultSpeed)
            } else {
                ContentUnavailableView("Show unavailable", systemImage: "questionmark.folder")
            }
        }
        .accessibilityIdentifier("wilted-library-list")
    }

    /// One Larder row, its swipes and its VoiceOver actions. A row under a feed section header is
    /// told so, and leaves the show out of its detail line. Kept out of `body` so the list type-checks quickly.
    @ViewBuilder
    private func episodeRow(_ row: LibraryRow, showsShowName: Bool, progress: EpisodeProgress?, finished: [ItemID: Date]) -> some View {
        // A tap on the row opens the episode. Not a NavigationLink: while the drag
        // handles show, the list is in edit mode and a link would stop navigating.
        LibraryRowView(
            row: row, media: model.mediaState(for: row.id),
            isPlaying: model.sameLogicalEpisode(playingID, row.id),
            onMedia: { model.performMediaAction($0, entryID: row.id) },
            canRequestAudio: model.canRequestAudio(for: row.id),
            onPlay: onPlay.map { play in { play(row) } },
            decisionStatus: model.decisionStatus(for: row.id),
            onDecision: { performRowDecision($0, entryID: row.id) },
            onCancelDecision: { model.cancelDecision(entryID: row.id, origin: .episodeRow) },
            player: player, deviceKind: model.deviceKind, progress: progress,
            isCompleted: LibraryListing.completionDate(row, finished: finished) != nil,
            voiceOverActions: voiceOverActions(for: row),
            showsShowName: showsShowName,
            showSettingsRoute: showSettingsRoute(for: row))
        .contentShape(Rectangle())
        .onTapGesture { opened = row.id }
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Open episode") { opened = row.id }
        .swipeActions(edge: .leading, allowsFullSwipe: true) { swipeButtons(leading(for: row), row: row) }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) { swipeButtons(trailing(for: row), row: row) }
        .listRowBackground(WiltedTheme.color(.card, scheme: colorScheme))
        .disabled(model.logicalRow(for: row.id) == nil)
    }

    private var isConfirming: Binding<Bool> {
        Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })
    }

    func restoreCompletion(_ entryID: ItemID) {
        model.performDecision(.restore, entryID: entryID, origin: .restoreCompletion)
    }

    func confirmSwipe(_ question: LibrarySwipe.Confirmation) {
        question.confirmed(on: model, origin: .swipeConfirmation)
    }

    func performRowDecision(_ action: LibraryDecisionAction, entryID: ItemID) {
        model.performDecision(action, entryID: entryID, origin: .episodeRow)
    }

    private func leading(for row: LibraryRow) -> [LibrarySwipe] {
        guard !row.isPreparationOnly else { return [] }
        return LibrarySwipe.leading(
            media: model.mediaState(for: row.id),
            canMarkCompleted: model.decisionActions(for: row).contains(.markDone))
    }

    private func trailing(for row: LibraryRow) -> [LibrarySwipe] {
        guard !row.isPreparationOnly else { return [] }
        return LibrarySwipe.trailing(
            media: model.mediaState(for: row.id), isPlaying: model.sameLogicalEpisode(playingID, row.id),
            canRequest: model.canRequestAudio(for: row.id))
    }

    private func swipeHint(for rows: [LibraryRow]) -> String? {
        LibrarySwipeHint.text(
            leading: rows.map { leading(for: $0) },
            trailing: rows.map { trailing(for: $0) })
    }

    /// What VoiceOver can do to a row by name: open it, plus every swipe action, through the same
    /// handler the swipe uses (so Remove and Mark completed still ask first).
    private func voiceOverActions(for row: LibraryRow) -> [LibraryRowVoiceAction] {
        let swipes = leading(for: row) + trailing(for: row)
        return [LibraryRowVoiceAction(name: "Open episode") { opened = row.id }]
            + swipes.map { item in LibraryRowVoiceAction(name: item.title) { perform(item, row: row) } }
    }

    private func showSettingsRoute(for row: LibraryRow) -> LibraryShowSettingsRoute? {
        guard row.kind == .podcastEpisode, let showID = row.showID,
              model.decisionContent.sources[showID]?.kind == .podcastFeed else { return nil }
        return LibraryShowSettingsRoute(showID: showID)
    }

    @ViewBuilder
    private func swipeButtons(_ items: [LibrarySwipe], row: LibraryRow) -> some View {
        ForEach(items, id: \.identifierWord) { item in
            // Not `role: .destructive`: that collapses the row before the question is answered.
            Button { perform(item, row: row) } label: { Label(item.title, systemImage: item.symbol) }
                .tint(swipeTint(item))
                .accessibilityIdentifier("wilted-library-swipe-\(item.identifierWord)-\(row.id.rawValue)")
        }
    }

    /// Download and Play act at once; Remove from Larder and Mark completed ask first.
    private func perform(_ item: LibrarySwipe, row: LibraryRow) {
        switch item {
        case .removeFromLarder:
            confirming = .removeFromLarder(row.id)
            model.journal?.note("confirmation-asked action=removeFromLarder entry=\(row.id.rawValue) method=swipeConfirmation")
        case .markCompleted:
            confirming = .markCompleted(row.id)
            model.journal?.note("confirmation-asked action=markDone entry=\(row.id.rawValue) method=swipeConfirmation")
        case .download: model.performMediaAction(.request, entryID: row.id)
        case .play, .pause: onPlay?(row)
        }
    }

    private func swipeTint(_ item: LibrarySwipe) -> Color {
        switch item {
        case .removeFromLarder: WiltedTheme.color(.error, scheme: colorScheme)
        case .markCompleted: WiltedTheme.color(.progress, scheme: colorScheme)
        default: WiltedTheme.color(.wiltedLeaf, scheme: colorScheme)
        }
    }

    /// "Larder · N" over an ungrouped list; the feed's name and its own count over each group.
    @ViewBuilder
    private func sectionHeader(_ section: LibraryRowSection, total: Int) -> some View {
        Text(section.title.map { "\($0) · \(section.rows.count)" } ?? header(count: total))
            .wiltedFont(.utility)
            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            .textCase(nil)
            .accessibilityIdentifier(section.title == nil ? "wilted-library-count" : "wilted-library-group-\(section.title ?? "")")
    }

    private func header(count: Int) -> String {
        let parts = [model.filter == .all ? nil : model.filter.title, model.kindFilter == .all ? nil : model.kindFilter.title]
            .compactMap { $0 }
        return parts.isEmpty ? "Larder · \(count)" : "\(parts.joined(separator: " · ")) · \(count)"
    }

    private var organizeMenu: some View {
        Menu {
            Section("Sort") {
                Picker("Sort", selection: Binding(get: { sort }, set: { onOrganize?($0, group) })) {
                    ForEach(LibrarySortOption.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            }
            Section("Group") {
                Picker("Group", selection: Binding(get: { group }, set: { onOrganize?(sort, $0) })) {
                    ForEach(LibraryGroupOption.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
            }
        } label: {
            let cue = LibraryToolbar.sortCue(sort: sort, group: group)
            Label(cue.label, systemImage: cue.symbol)
        }
        .frame(minWidth: WiltedTheme.Spacing.minimumTouchTarget, minHeight: WiltedTheme.Spacing.minimumTouchTarget)
        .accessibilityIdentifier("wilted-library-organize")
    }

    private var filterMenu: some View {
        Menu {
            Section("Show") {
                Picker("Show", selection: $model.filter) {
                    ForEach(LibraryFilter.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
            }
            Section("Kind") {
                Picker("Kind", selection: $model.kindFilter) {
                    ForEach(LibraryKindFilter.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
            }
        } label: {
            let cue = LibraryToolbar.filterCue(model.filter, kind: model.kindFilter)
            Label(cue.label, systemImage: cue.symbol)
        }
        .frame(minWidth: WiltedTheme.Spacing.minimumTouchTarget, minHeight: WiltedTheme.Spacing.minimumTouchTarget)
        .accessibilityIdentifier("wilted-library-filter")
    }

    @ViewBuilder private var emptyState: some View {
        if model.isRefreshing && model.queued.isEmpty {
            HStack(spacing: WiltedTheme.Spacing.medium) {
                WiltedLoadingMotif(size: .compact)
                Text("Fetching the Larder").wiltedFont(.body)
            }
            .accessibilityIdentifier("wilted-library-loading")
        } else if model.preparedCount == 0 {
            ContentUnavailableView {
                Label("Nothing prepared yet", symbol: .larder)
            } description: {
                Text("Episodes prepared on your Mac appear here, ready to fetch.")
            }
            .listRowBackground(Color.clear)
            .accessibilityIdentifier("wilted-library-empty")
        } else {
            ContentUnavailableView {
                Label("No matching episodes", systemImage: "magnifyingglass")
            } description: {
                Text("Change the filter or the search to see more of the Larder.")
            }
            .listRowBackground(Color.clear)
            .accessibilityIdentifier("wilted-library-no-results")
        }
    }
}

struct LibraryCloudStatusSection: View {
    @ObservedObject var state: LibraryCloudState
    var suppressed = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !suppressed && state.isInjected && (state.notice != nil || state.refreshing) {
            Section {
                HStack(spacing: WiltedTheme.Spacing.small) {
                    if state.refreshing {
                        WiltedLoadingMotif(size: .compact)
                    } else {
                        Image(systemName: "icloud.slash").accessibilityHidden(true)
                    }
                    Text(state.notice ?? "Refreshing cloud episodes…")
                }
                .wiltedFont(.utility)
                .foregroundStyle(WiltedStatusTone.caution.color(colorScheme))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(state.refreshing
                    ? "wilted-library-cloud-progress" : "wilted-library-cloud-status")
            }
        }
    }
}

/// The episode's artwork at thumbnail size, with a cabbage tile as placeholder while it loads, when the
/// Mac published none, or when it fails. Decorative: the title carries the meaning.
struct LibraryArtwork: View {
    let url: URL?
    var side: CGFloat = 56
    /// True in a list row, where the title carries the meaning; false where the artwork is its own
    /// element and needs an identifier and label.
    var isDecorative = true

    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() } else { placeholder }
                }
            } else {
                placeholder
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: WiltedTheme.Spacing.small))
        .accessibilityHidden(isDecorative)
    }

    /// The cabbage tile, the Wilted mark for an episode, at the artwork's size.
    private var placeholder: some View {
        WiltedProduceTile(symbol: .cabbage, size: side)
    }
}

#if DEBUG
/// Preview-only data: a Mac writer and an iPhone reader on one in-memory server.
enum LibraryPreviewData {
    @MainActor static func model() async -> LibraryAppModel {
        let server = InMemoryLibraryServer(writerDeviceID: "mac")
        let mac = InMemoryLibraryTransport(deviceID: "mac", server: server)
        let show = LibrarySource(id: try! ItemID(rawValue: "show-1"), kind: .podcastFeed, title: "Example Show")
        var changes: [LibraryChange] = [.source(show)]
        for (index, title) in ["Queued first", "Queued second"].enumerated() {
            let id = try! ItemID(rawValue: "entry-\(index)")
            let entry = try! LibraryEntry(
                id: id, kind: .podcastEpisode, sourceID: show.id, title: title, summary: "",
                publishedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 1_800 + Double(index) * 600)
            changes += [.entry(entry), .slot(try! QueueSlot(entryID: id, sortKey: Double(index)))]
        }
        let pending = changes.enumerated().map { PendingLibraryChange(localSeq: UInt64($0.offset + 1), change: $0.element, baseVersion: 0) }
        _ = try? await mac.push(changes: pending)
        try? await mac.publishDeviceLink(LibraryDeviceLink(deviceID: "phone", linkedAt: Date()))
        return LibraryAppModel(transport: InMemoryLibraryTransport(deviceID: "phone", server: server), deviceID: "phone")
    }
}

private struct LibraryPreviewHost: View {
    @State private var model: LibraryAppModel?

    var body: some View {
        Group {
            if let model { LibraryRoot(model: model) } else { WiltedLoadingMotif() }
        }
        .task { model = await LibraryPreviewData.model() }
    }
}

#Preview("Larder") {
    LibraryPreviewHost().preferredColorScheme(.dark)
}
#endif
