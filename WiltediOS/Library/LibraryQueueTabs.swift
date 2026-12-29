import SwiftUI
import WiltedDomain
import WiltedLibrary

/// Navigation belongs to the window. Playback, requests and synchronization
/// belong to the single runtime held above all three stacks.
struct LibraryQueueTabs: View {
    enum Destination: String, Hashable { case larder, new, notebook }
    @ObservedObject var model: LibraryAppModel
    @ObservedObject var player: LibraryPlayer
    @ObservedObject var settings: LibrarySettingsStore
    @Binding var destination: String
    let onExpand: () -> Void
    let onSettings: () -> Void
    let onAdd: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TabView(selection: $destination) {
            Tab("Larder", systemImage: "tray.full", value: Destination.larder.rawValue) {
                NavigationStack {
                    LibraryListView(
                        model: model, playingID: player.isPlaying ? player.item?.entryID : nil,
                        onPlay: { row in Task { await model.playCached(row) } }, player: player,
                        defaultSpeed: settings.defaultSpeed, sort: settings.listSort, group: settings.listGroup,
                        onOrganize: { sort, group in settings.listSort = sort; settings.listGroup = group },
                        onExpand: onExpand, isSelected: destination == Destination.larder.rawValue)
                        .toolbar { actions }
                }
            }
            Tab("New", systemImage: "rectangle.stack", value: Destination.new.rawValue) {
                NavigationStack {
                    newEpisodes.toolbar { actions }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { transport(on: .new) }
            }
            .badge(model.newEpisodeRows.count)
            Tab("Notebook", systemImage: "bookmark", value: Destination.notebook.rawValue) {
                NavigationStack {
                    LibraryNotebookView(model: model, player: player)
                        .toolbar { actions }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { transport(on: .notebook) }
            }
        }
        .onChange(of: model.accountQuarantined, initial: true) {
            if model.accountQuarantined { destination = Destination.larder.rawValue }
        }
    }

    private var newEpisodes: some View {
        List {
            if let banner = model.syncBanner {
                LibrarySyncBannerView(banner: banner) { Task { await model.recoverFromAccountChange() } }
            }
            if model.newEpisodeRows.isEmpty && model.unlistedNewEpisodeConflictNotices.isEmpty {
                ContentUnavailableView("No new episodes", systemImage: "tray",
                    description: Text("Pull to refresh or add a show."))
            }
            LibraryNewEpisodesSection(model: model)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(WiltedTheme.color(.page, scheme: scheme))
        .refreshable { await model.pullToRefresh() }
        .navigationTitle("New")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("wilted-new-list")
    }

    @ToolbarContentBuilder private var actions: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: onSettings) { Label("Settings", systemImage: "gearshape") }
                .frame(minWidth: WiltedTheme.Spacing.minimumTouchTarget, minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                .accessibilityIdentifier("wilted-library-settings-button")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onAdd) { Label("Add", systemImage: "plus") }
                .frame(minWidth: WiltedTheme.Spacing.minimumTouchTarget, minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                .accessibilityIdentifier("wilted-library-add-button")
        }
    }

    @ViewBuilder private func transport(on tab: Destination) -> some View {
        if destination == tab.rawValue {
            if let request = model.continuationRequest {
                Button { destination = Destination.larder.rawValue } label: {
                    HStack {
                        WiltedLoadingMotif(size: .compact)
                        Text(model.continuationTitle(request.offer.entryID)).lineLimit(1)
                        Spacer()
                        Text("View progress")
                    }
                    .padding(.horizontal)
                    .frame(minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                }
                .background(WiltedTheme.color(.card, scheme: scheme))
            } else if player.item != nil || player.status != .idle || model.playbackCommand != nil {
                LibraryMiniPlayer(player: player, onExpand: onExpand, command: model.playbackCommand,
                    onRetry: { Task { await model.retryFailedStart() } }, model: model)
            }
        }
    }
}

/// Exactly one logical subject owns the slot. Filtering its duplicate is
/// presentation only. The ordered media inventory and auto-advance stay intact.
enum LibraryListeningSlot: Equatable {
    case empty, notice
    case offer(ItemID), transfer(ItemID), local(ItemID?)

    var entryID: ItemID? {
        switch self {
        case .empty, .notice: nil
        case let .offer(id), let .transfer(id): id
        case let .local(id): id
        }
    }

    @MainActor static func resolve(_ model: LibraryAppModel, _ player: LibraryPlayer) -> Self {
        if let command = model.playbackCommand { return .local(command.entryID) }
        if player.isPlaying || player.speechHold != nil { return .local(player.item?.entryID) }
        if !model.accountQuarantined, let request = model.continuationRequest {
            return .transfer(request.offer.entryID)
        }
        let preferLocal = player.item.map { model.sameLogicalEpisode(model.preferredPhoneEntry, $0.entryID) } ?? false
        if !model.accountQuarantined, let offer = model.continuation, !preferLocal {
            return .offer(offer.entryID)
        }
        if player.item != nil || player.status != .idle { return .local(player.item?.entryID) }
        return model.handoffMessage == nil ? .empty : .notice
    }
}

extension LibraryAppModel {
    func waitingRows(excluding active: ItemID?) -> [LibraryRow] {
        guard let active else { return visibleRows }
        return visibleRows.filter { !sameLogicalEpisode(active, $0.id) }
    }
}

struct LibraryListeningHeader: View {
    @ObservedObject var model: LibraryAppModel
    @ObservedObject var player: LibraryPlayer
    let slot: LibraryListeningSlot
    let compact: Bool
    let onExpand: () -> Void
    let showDetails: (ItemID) -> Void
    @Environment(\.colorScheme) private var scheme

    private var details: (() -> Void)? {
        guard let id = slot.entryID, model.logicalRow(for: id) != nil else { return nil }
        return { showDetails(model.logicalEntryID(id)) }
    }

    @ViewBuilder private var detailsButton: some View {
        if let details {
            Button(action: details) {
                Text("Episode details")
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("wilted-listening-details")
        }
    }

    private var otherDevice: (() -> Void)? {
        guard model.continuation != nil, !model.accountQuarantined,
              model.playbackCommand == nil, !player.isPlaying, player.speechHold == nil else { return nil }
        return { model.preferredPhoneEntry = nil }
    }

    @ViewBuilder var body: some View {
        if slot != .empty {
            VStack(spacing: 0) {
                switch slot {
                case .offer, .transfer, .notice:
                    let back = player.item.flatMap { item in
                        model.continuationRequest == nil ? "Back to \(item.title) on this \(model.deviceKind)" : nil
                    }
                    LibraryContinueBanner(model: model, compact: compact, onDetails: compact ? details : nil,
                        onBack: compact && back != nil && slot != .notice ? { model.preferredPhoneEntry = player.item?.entryID } : nil,
                        backLabel: back ?? "")
                    if (!compact || slot == .notice) && (back != nil || details != nil) {
                        HStack {
                            detailsButton
                            if let back {
                                Button { model.preferredPhoneEntry = player.item?.entryID } label: {
                                    Label(back, systemImage: "arrow.uturn.left").lineLimit(2)
                                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("wilted-listening-local")
                            }
                        }
                        .frame(minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                        .padding(.horizontal)
                    }
                case .local:
                    if let message = model.handoffMessage, model.continuation == nil {
                        Text(message).wiltedFont(.utility)
                    }
                    LibraryMiniPlayer(player: player, onExpand: onExpand, command: model.playbackCommand,
                        onRetry: { Task { await model.retryFailedStart() } }, model: model, expanded: !compact,
                        onDetails: compact ? details : nil, onOtherDevice: compact ? otherDevice : nil)
                    if !compact && (details != nil || otherDevice != nil) {
                        HStack {
                            detailsButton
                            Spacer()
                            if let otherDevice {
                                Button(action: otherDevice) {
                                    Text("Other device")
                                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("wilted-listening-other")
                            }
                        }
                        .wiltedFont(.utility)
                        .frame(minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                        .padding(.horizontal)
                    }
                case .empty: EmptyView()
                }
            }
            .background(WiltedTheme.color(.card, scheme: scheme))
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("wilted-listening-slot")
        }
    }
}
