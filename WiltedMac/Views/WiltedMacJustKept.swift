import SwiftUI

extension WiltedMacModel {
    struct KeptRow: Identifiable {
        let id: WiltedMacNavigationState.Receipt
        let episode: WiltedMacEpisode
        let saving: Bool
        let failed: Bool
    }

    /// Read one live row per exact reference. Never let a linked replacement
    /// inherit the download, retry or play button of an earlier source.
    var keptRows: [KeptRow] {
        let saving = Set(queueUI.saving)
        let items = Dictionary(episodes.map { (WiltedMacNavigationState.Receipt($0), $0) },
                               uniquingKeysWith: { first, _ in first })
        let queued = Set(podcastQueueIDs)
        var seen = Set<WiltedMacNavigationState.Receipt>()
        return (queueUI.saving + navigationState.kept).compactMap { key in
            guard seen.insert(key).inserted, let episode = items[key], episode.retiredAt == nil,
                  episode.removalKind == nil, !hiddenEpisodeIDs.contains(key.episodeID),
                  saving.contains(key) || !logicalMemberIDs(episode.id).isDisjoint(with: queued) else { return nil }
            let failed = !saving.contains(key) && episode.lifecyclePresentation.isFailure
                && backingEpisode(for: episode)?.id == key.episodeID
            return KeptRow(id: key, episode: episode, saving: saving.contains(key), failed: failed)
        }
    }

    /// The raw source can change under a receipt after linking. Only reveal
    /// the current representative. Playing it remains a separate decision.
    func showLinkedKept(_ ref: WiltedMacNavigationState.Receipt) {
        guard selectedNavigation == .feeds, let row = keptRows.first(where: { $0.id == ref }),
              !row.saving, let backing = backingEpisode(for: row.episode),
              backing.id != ref.episodeID else { return }
        let representative = logicalRepresentativeID(backing.id)
        let loaded = isPodcastPlayback && currentPodcastEpisodeID == backing.id
        guard loaded || larderWaitingEpisodes.contains(where: { $0.id == representative }) else { return }
        queueUI.returnToFeeds = true
        navigationState.sideList = nil
        setReader(nil)
        if !loaded {
            revealQueuedItem(representative)
            let group = Self.larderGroup(for: backing)
            let snapshot = queuePresentation
            if snapshot.active.contains(where: { $0.id == representative })
                || snapshot.failures.contains(where: { $0.id == representative }) {
                navigationState.sideList = .work
            } else if group != .playable { larderFilter = group }
        }
        selectedNavigation = .larder
    }

    func playKept(_ ref: WiltedMacNavigationState.Receipt) {
        guard selectedNavigation == .feeds, let row = keptRows.first(where: { $0.id == ref }),
              !row.saving, canPlayEpisode(row.episode), !row.episode.isPlayed,
              let target = backingEpisode(for: row.episode), target.id == ref.episodeID,
              playbackCommands.pending?.command.itemID != target.id else { return }
        let previous = playbackCommands.generation
        let origin = queueUI.navigationSerial
        let owner = queueUI.ownerGeneration
        playLarderEpisode(target)
        let token = playbackCommands.generation
        guard token != previous, let start = playbackCommands.tail else { return }
        Task { @MainActor [weak self] in
            await start.value
            guard let self, self.queueUI.ownerGeneration == owner, self.queueUI.navigationSerial == origin,
                  self.selectedNavigation == .feeds, self.playbackCommands.generation == token,
                  self.playbackCommands.failure == nil, self.playback?.isPlaying == true,
                  self.playback?.itemID?.rawValue == target.id else { return }
            self.queueUI.returnToFeeds = true
            self.navigationState.sideList = nil
            self.larderFilter = nil
            self.selectedNavigation = .larder
        }
    }
}

struct WiltedMacJustKept: View {
    @Bindable var model: WiltedMacModel
    let rows: [WiltedMacModel.KeptRow]
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollViewReader { scroll in
            let failed = rows.filter(\.failed)
            VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                HStack {
                    Text("Just kept").wiltedFont(.title).accessibilityAddTraits(.isHeader)
                    Text("\(rows.count)").wiltedFont(.utility)
                    Spacer()
                    Button("Clear") { model.navigationState.kept = [] }
                        .disabled(rows.allSatisfy(\.saving))
                        .help("Clear receipts. Episodes and work stay in Larder.")
                }
                if let first = failed.first {
                    Button("Needs attention · \(failed.count)") { scroll.scrollTo(first.id, anchor: .top) }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                        if rows.isEmpty {
                            Text("Items you keep appear here. You can also find them in Larder.")
                                .wiltedFont(.body).fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(rows) { row in
                            Group {
                                if row.saving {
                                    HStack {
                                        WiltedLoadingMotif(size: .compact)
                                        Text(row.episode.title).wiltedFont(.body)
                                        Spacer()
                                        Text("Saving…").wiltedFont(.utility)
                                    }
                                } else {
                                    WiltedMacWorkRow(model: model, episode: row.episode, receipt: row.id)
                                }
                            }
                            .id(row.id)
                            Divider()
                        }
                    }
                }
            }
            .padding(WiltedTheme.Spacing.large)
            .background(WiltedTheme.color(.page, scheme: scheme))
            .accessibilityIdentifier("wilted-just-kept")
        }
    }
}
