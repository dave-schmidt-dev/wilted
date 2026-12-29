import SwiftUI
import WiltedProducer

struct WiltedMacQueueDestinations: View {
    @Bindable var model: WiltedMacModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
            destination(.larder)
            destination(.feeds)
            Menu {
                WiltedMacPlaylistChoices(model: model)
            } label: {
                Label("Playlists", symbol: PlaylistKind.manual.symbol)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .padding(.horizontal, WiltedTheme.Spacing.small)
            .padding(.vertical, WiltedTheme.Spacing.xSmall)
            .background(selectionColor(playlistSelected), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityAddTraits(playlistSelected ? .isSelected : [])
            .accessibilityIdentifier("wilted-choose-playlist")
            destination(.notebook)
        }
        .labelStyle(.titleAndIcon)
    }

    private var playlistSelected: Bool {
        if case .playlist = model.selectedNavigation { return true }
        return false
    }

    private func selectionColor(_ selected: Bool) -> Color {
        WiltedTheme.color(.wiltedLeaf, scheme: scheme).opacity(selected ? 0.15 : 0)
    }

    private func destination(_ route: WiltedMacNavigation) -> some View {
        let selected = model.selectedNavigation == route
        let count = model.sidebarCount(for: route) ?? 0
        return Button {
            model.setReader(nil)
            model.selectedNavigation = route
        } label: {
            HStack(spacing: WiltedTheme.Spacing.xSmall) {
                Label(route.title, symbol: route.symbolName)
                if count > 0 {
                    Text("\(count)").wiltedFont(.utility).monospacedDigit()
                        .accessibilityLabel(WiltedMacModel.sidebarCountPhrase(count, for: route))
                }
            }
            .padding(.horizontal, WiltedTheme.Spacing.small)
            .padding(.vertical, WiltedTheme.Spacing.xSmall)
            .background(selectionColor(selected), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(WiltedTheme.color(selected ? .wiltedLeaf : .primaryText, scheme: scheme))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("wilted-destination-\(route.rawValue)")
    }
}

struct WiltedMacPlaylistChoices: View {
    @Bindable var model: WiltedMacModel

    var body: some View {
        ForEach(model.playlists.playlists, id: \.id) { playlist in
            Button {
                model.setReader(nil)
                model.selectedNavigation = .playlist(playlist.id)
            } label: { Label(playlist.name, symbol: playlist.kind.symbol) }
        }
        Divider()
        Button("New Playlist") { Task { await model.createPlaylist(kind: .manual) } }
        Button("New Smart Playlist") { Task { await model.createPlaylist(kind: .automatic) } }
    }
}

struct WiltedMacQueueUtilities: View {
    @Bindable var model: WiltedMacModel
    let compact: Bool
    @State private var showing = false

    var body: some View {
        let activity = WiltedMacSidebar(model: model, mode: .full) { _ in }
        Button { showing.toggle() } label: {
            let symbol = activity.publicationNeedsAttention ? "exclamationmark.triangle" : "iphone"
            if compact { Image(systemName: symbol) }
            else { Label("Activity", systemImage: symbol).labelStyle(.titleAndIcon) }
        }
        .accessibilityLabel("Activity")
        .accessibilityValue(activity.publicationSummary)
        .accessibilityIdentifier("wilted-toolbar-activity")
        .help(activity.publicationHelp)
        .popover(isPresented: $showing) { WiltedMacActivityContent(model: model) }
    }
}
