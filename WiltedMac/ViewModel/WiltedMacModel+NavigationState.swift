import Foundation
import SwiftUI

/// Window state the reader chooses and the app keeps across launches.
extension WiltedMacModel {
    static let sidebarVisiblePreferenceKey = "wilted.navigation.sidebar.visible"
    static let sidebarCountsPreferenceKey = "wilted.navigation.sidebar.counts"

    var urlDraft: String {
        get { navigationState.urlDraft }
        set { navigationState.urlDraft = newValue }
    }
    var podcastFeedDraft: String {
        get { navigationState.podcastFeedDraft }
        set { navigationState.podcastFeedDraft = newValue }
    }

    /// The destination picker retains the old label preference.
    func toggleSidebar() {
        isSidebarVisible.toggle()
    }

    /// The label the toolbar button and the menu command carry.
    var sidebarToggleTitle: String {
        isSidebarVisible ? "Use compact navigation" : "Show destination labels"
    }

    /// Count all ready items independent of the temporary list filters.
    var sidebarReadyCount: Int {
        let loadedArticle = isNowPlaying && !isPodcastPlayback ? currentArticle?.id : nil
        return larderUnfilteredEpisodes(in: .playable).count
            + articles.count { $0.isReady && $0.id != loadedArticle }
    }

    /// Everything Feeds asks Keep or Skip about, matching the Feeds header count.
    var feedsDecisionCount: Int { feedsEpisodeCandidates.count + feedsOfferedArticles.count }

    /// The number a sidebar row carries when counts are on, or nil for none.
    /// Zero is nil: an empty row needs no figure.
    func sidebarCount(for destination: WiltedMacNavigation) -> Int? {
        guard showsSidebarCounts else { return nil }
        let count: Int
        switch destination {
        case .larder: count = sidebarReadyCount
        case .feeds: count = feedsDecisionCount
        case .notebook, .settings, .playlist: return nil
        }
        return count > 0 ? count : nil
    }

    /// The words a counted row adds to its tooltip and accessibility label.
    static func sidebarCountPhrase(_ count: Int, for destination: WiltedMacNavigation) -> String {
        destination == .feeds ? "\(count) to decide" : "\(count) ready"
    }
}

// MARK: - Retained navigation state

extension WiltedMacModel {
    static let navigationStatePreferenceKey = "wilted.navigation.state"

    /// Reads the saved value at launch. Unknown fields default; episodes that are not loaded yet are
    /// pruned by `pruneNavigationState()` once the library is.
    func restoreNavigationState() {
        navigationState = WiltedMacNavigationState.restored(
            from: preferences.data(forKey: Self.navigationStatePreferenceKey))
        // Assigning the state bypasses the `librarySearchQuery` setter, so the restored query's transcript
        // search is scheduled here. With no store yet (a production launch) this is a no-op; bootstrap
        // schedules it again once the store is ready.
        scheduleTranscriptSearch()
    }

    func persistNavigationState() {
        var saved = navigationState
        // A job opened from Feeds belongs to that visit. Restore the listener's tab on relaunch.
        if queueUI.returnToFeeds && saved.sideList == .work { saved.sideList = nil }
        if saved == .empty {
            preferences.removeObject(forKey: Self.navigationStatePreferenceKey)
        } else if let data = try? JSONEncoder().encode(saved) {
            preferences.set(data, forKey: Self.navigationStatePreferenceKey)
        }
    }

    /// Called only after a successful library read. Queue order and the user's
    /// sort have separate owners, neither of which is written during restoration.
    func pruneNavigationState() {
        let available = episodes.filter { $0.retiredAt == nil && !hiddenEpisodeIDs.contains($0.id) }
        var pruned = navigationState.pruned(knownEpisodeIDs: Set(available.map(\.id)))
        pruned.kept.removeAll { key in !available.contains(where: key.matches) }
        let items = Set(available.map(\.id)).union(articles.map(\.id)).union(cloudLarderEpisodeIDs)
        if let focus = pruned.queueFocus, !items.contains(focus) { pruned.queueFocus = nil }
        func valid(_ anchor: String?) -> String? {
            guard let anchor else { return nil }
            for prefix in ["queue-row-", "decision-row-"] where anchor.hasPrefix(prefix) {
                return items.contains(String(anchor.dropFirst(prefix.count))) ? anchor : nil
            }
            return anchor
        }
        pruned.scrollAnchors = pruned.scrollAnchors.compactMapValues(valid)
        if let reader = pruned.reader,
           !items.contains(reader.itemID) || WiltedMacPlayerSection(rawValue: reader.section) == nil
            || WiltedMacNavigation(rawValue: reader.destination) == nil {
            pruned.reader = nil
        } else {
            let anchor = valid(pruned.reader?.returnAnchor)
            pruned.reader?.returnAnchor = anchor
        }
        if pruned != navigationState { navigationState = pruned }
    }

    /// The Clear action: forget the saved view and start from the defaults.
    func clearNavigationState() {
        navigationState = .empty
        scheduleTranscriptSearch()
    }

    var hasRetainedNavigationState: Bool { navigationState != .empty }

    /// A destination's saved scroll anchor, as a binding for `scrollPosition(id:)`.
    func scrollAnchor(for destination: WiltedMacNavigation) -> Binding<String?> {
        Binding(
            get: { self.navigationState.scrollAnchors[destination.rawValue] },
            set: { anchor in
                guard self.navigationState.scrollAnchors[destination.rawValue] != anchor else { return }
                self.navigationState.scrollAnchors[destination.rawValue] = anchor
            })
    }
}
