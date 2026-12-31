import Foundation

/// Everything the reader would expect to find where they left it: the Feeds selection and disclosure,
/// where each destination was scrolled to, the Larder filter and search, and the two composer drafts.
/// One value, owned by the model and persisted as one preference, so a destination switch and a
/// relaunch restore the same thing. Sort and grouping keep their own preference keys.
struct WiltedMacNavigationState: Codable, Equatable {
    static let empty = WiltedMacNavigationState()

    enum SideList: String, Codable { case work, kept, chooser }
    /// The wide Larder's second column. Nil means the automatic choice.
    enum LarderPane: String, Codable { case work, transcript }
    struct Receipt: Codable, Equatable, Hashable, Identifiable {
        let feedID: String?
        let episodeID: String
        var id: Self { self }
        init(_ episode: WiltedMacEpisode) {
            feedID = episode.feedID
            episodeID = episode.id
        }
        func matches(_ episode: WiltedMacEpisode) -> Bool {
            episode.id == episodeID && episode.feedID == feedID
        }
    }
    struct Reader: Codable, Equatable {
        var section: String
        let itemID: String
        let destination: String
        var returnAnchor: String?
        var clipID: String?
        var follows = true
    }
    var sideList: SideList?
    var larderPane: LarderPane?
    var kept: [Receipt] = []
    var reader: Reader?
    var lastFeedFocus: String?
    var queueFocus: String?
    var selectedFeedEpisodeIDs: Set<String> = []
    var isOffListExpanded = false
    /// The top visible anchor of each destination, keyed by `WiltedMacNavigation.rawValue`.
    var scrollAnchors: [String: String] = [:]
    /// A `WiltedMacLarderGroup.rawValue`, nil for the default Ready view.
    var larderFilter: String?
    var librarySearchQuery = ""
    var urlDraft = ""
    var podcastFeedDraft = ""

    init() {}

    /// `larderFilter` is stored under `menuFilter`, the name it had before the Menu became the Larder.
    private enum CodingKeys: String, CodingKey {
        case sideList, larderPane, kept, reader, lastFeedFocus, queueFocus
        case selectedFeedEpisodeIDs, isOffListExpanded, scrollAnchors
        case larderFilter = "menuFilter"
        case librarySearchQuery, urlDraft, podcastFeedDraft
    }

    /// Tolerant of a missing, added or reordered field: a stored value from another build restores
    /// what it can and defaults the rest.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sideList = try? values.decode(SideList.self, forKey: .sideList)
        larderPane = try? values.decode(LarderPane.self, forKey: .larderPane)
        kept = (try? values.decode([Receipt].self, forKey: .kept)) ?? []
        reader = try? values.decode(Reader.self, forKey: .reader)
        lastFeedFocus = try values.decodeIfPresent(String.self, forKey: .lastFeedFocus)
        queueFocus = try values.decodeIfPresent(String.self, forKey: .queueFocus)
        selectedFeedEpisodeIDs = try values.decodeIfPresent(Set<String>.self, forKey: .selectedFeedEpisodeIDs) ?? []
        isOffListExpanded = try values.decodeIfPresent(Bool.self, forKey: .isOffListExpanded) ?? false
        scrollAnchors = Self.migratingLegacyAnchors(
            try values.decodeIfPresent([String: String].self, forKey: .scrollAnchors) ?? [:])
        larderFilter = try values.decodeIfPresent(String.self, forKey: .larderFilter)
        librarySearchQuery = try values.decodeIfPresent(String.self, forKey: .librarySearchQuery) ?? ""
        urlDraft = try values.decodeIfPresent(String.self, forKey: .urlDraft) ?? ""
        podcastFeedDraft = try values.decodeIfPresent(String.self, forKey: .podcastFeedDraft) ?? ""
    }

    /// Anchors stored while the Larder was the Menu: the destination key was `menu` and its anchor ids began `menu-`.
    /// An anchor already stored under the Larder's own name wins.
    static func migratingLegacyAnchors(_ stored: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, anchor) in stored {
            let legacy = key == WiltedMacNavigation.legacyLarderRawValue
            let migratedKey = legacy ? WiltedMacNavigation.larder.rawValue : key
            let migratedAnchor = legacy && anchor.hasPrefix("menu-") ? "larder-" + anchor.dropFirst("menu-".count) : anchor
            if legacy, result[migratedKey] != nil { continue }
            result[migratedKey] = migratedAnchor
        }
        if let current = stored[WiltedMacNavigation.larder.rawValue] { result[WiltedMacNavigation.larder.rawValue] = current }
        return result
    }

    /// The value with everything that no longer exists dropped: episodes that left the library,
    /// destinations this build does not have, and a filter this build does not know.
    func pruned(knownEpisodeIDs: Set<String>) -> WiltedMacNavigationState {
        var result = self
        result.selectedFeedEpisodeIDs.formIntersection(knownEpisodeIDs)
        if let lastFeedFocus, !knownEpisodeIDs.contains(lastFeedFocus) { result.lastFeedFocus = nil }
        result.kept.removeAll { !knownEpisodeIDs.contains($0.episodeID) }
        result.scrollAnchors = scrollAnchors.filter { WiltedMacNavigation(rawValue: $0.key) != nil }
        if let filter = larderFilter, WiltedMacLarderGroup(rawValue: filter) == nil { result.larderFilter = nil }
        return result
    }

    static func restored(from data: Data?) -> WiltedMacNavigationState {
        data.flatMap { try? JSONDecoder().decode(WiltedMacNavigationState.self, from: $0) } ?? .empty
    }
}
