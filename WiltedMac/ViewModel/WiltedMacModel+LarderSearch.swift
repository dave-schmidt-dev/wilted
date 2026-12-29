import Foundation
import WiltedLibrary
import Observation
import AppKit
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
#endif

#if WILTED_CLOUDKIT_LIVE
import CloudKit
#endif

extension WiltedMacModel {
    /// The articles a search admits. Articles are the Larder's second list, so
    /// they narrow with the same rule rather than disappearing under a query.
    var larderSearchArticleResults: [WiltedMacArticle] {
        guard isSearchingLarder else { return articles }
        return articles.filter { article in
            Self.matches(.article(article), query: trimmedSearchQuery,
                         transcriptMatches: transcriptSearchMatches)
        }
    }

    func matchesLarderSearch(_ episode: WiltedMacEpisode) -> Bool {
        Self.matches(WiltedMacLibraryItem(episode: episode), query: trimmedSearchQuery,
                     transcriptMatches: transcriptSearchMatches)
    }

    /// What the Larder's search field matches.
    ///
    /// Separated from the list so the rule can be read and tested on its own:
    /// the field sits above rows that each show a line of show notes, and
    /// matching only the title made those visible words unfindable.
    nonisolated static func matches(
        _ item: WiltedMacLibraryItem,
        query: String,
        transcriptMatches: Set<String> = []
    ) -> Bool {
        guard !query.isEmpty else { return true }
        return item.title.localizedCaseInsensitiveContains(query)
            || item.source.localizedCaseInsensitiveContains(query)
            || item.searchableDetail.localizedCaseInsensitiveContains(query)
            || transcriptMatches.contains(item.id)
    }

    /// Asks the store which transcripts match, once the field goes quiet.
    ///
    /// Debounced because every call reads transcript text from disk, and
    /// checked against the live query on the way back because a slow answer
    /// must not repopulate the list for a search the reader has moved off.
    /// Cancellation alone would not settle it: a task can finish its read just
    /// before the cancel lands.
    func scheduleTranscriptSearch() {
        transcriptSearchTask?.cancel()
        let query = trimmedSearchQuery
        guard query.count >= Self.transcriptSearchMinimumLength, let store else {
            transcriptSearchTask = nil
            isSearchingTranscripts = false
            transcriptSearchMatches = []
            return
        }
        isSearchingTranscripts = true
        transcriptSearchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.transcriptSearchDebounce)
            guard !Task.isCancelled else { return }
            let found = (try? await store.itemIDsWithTranscript(matching: query)) ?? []
            guard !Task.isCancelled, let self else { return }
            guard self.trimmedSearchQuery == query else { return }
            self.transcriptSearchMatches = Set(found.map(\.rawValue))
            self.isSearchingTranscripts = false
        }
    }

    /// Feeds asks one question, and this is its data: the episodes that
    /// arrived and are not waiting on the Larder yet. An episode already on the
    /// Larder is not in Feeds.
    var feedsEpisodeCandidates: [WiltedMacEpisode] {
        let waiting = Set(podcastQueueIDs)
        let active = Set(episodes.lazy.filter {
            $0.removalKind == nil && $0.retiredAt == nil && !self.hiddenEpisodeIDs.contains($0.id)
        }.map(\.id))
        return larderVisibleEpisodes.filter { episode in
            let association = episodeAssociations[episode.id].flatMap { $0.isSupported ? $0 : nil }
            let members = association.map { Set($0.memberIDs.map(\.rawValue)) } ?? [episode.id]
            let removal: LibraryRemoval = switch episode.removalKind {
            case .retired: .retired
            case .dismissed: .dismissed
            case nil: .none
            }
            let hasActiveMember = !members.isDisjoint(with: active)
            let projectsNew = LibraryUndecidedEpisodeProjection.isNewEpisodeCandidate(
                kind: .podcastEpisode, removal: removal, groupIsTerminal: association?.isTerminal,
                groupHasActiveMember: hasActiveMember, isQueued: !members.isDisjoint(with: waiting),
                isAudiobook: episode.isAudiobook)
            return projectsNew && !pendingFeedDecisionIDs.contains(episode.id)
        }
    }

    /// Compatibility ordering for model callers that need the established Feeds default.
    /// The page applies its independently remembered list order to `feedsEpisodeCandidates`.
    var feedsEpisodes: [WiltedMacEpisode] {
        Self.sortedLarderEpisodes(feedsEpisodeCandidates, by: feedsSort)
    }

    func sortedLarderEpisodeIDs(
        _ ids: [String],
        by sort: WiltedMacLarderSort
    ) -> [String] {
        guard sort != .custom else { return ids }
        // Every Larder render reads this, so each id's key is built once
        // rather than scanning `episodes` twice per comparison. The first row
        // for an id wins, as the scan it replaces did.
        let wanted = Set(ids)
        let rows = Dictionary(episodes.lazy.filter { wanted.contains($0.id) }.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        let keys = rows.mapValues(WiltedMacEpisodeListOrder.key(for:))
        // The episode playing now keeps its place, because the reader is in
        // the middle of it. Every other row sorts around it: the old code
        // pinned the prefix before the current row and sorted only the rows
        // after it, so entries before the current index never moved.
        var rest = ids
        var current: (id: String, index: Int)?
        if let currentID = currentPodcastEpisodeID, let currentIndex = ids.firstIndex(of: currentID) {
            rest.remove(at: currentIndex)
            current = (currentID, currentIndex)
        }
        // The morning report is built for the head of the Larder, and it is
        // the newest row, so Age descending would bury it at the end. Reports
        // keep the order they already hold and lead every calculated sort;
        // Custom returns above and leaves the durable order alone.
        let reports = rest.filter { rows[$0]?.isReport == true }
        let sorted = rest.filter { rows[$0]?.isReport != true }
            .sorted { larderSortPrecedes($0, $1, keys: keys, by: sort) }
        var result = reports + sorted
        if let current { result.insert(current.id, at: min(current.index, result.count)) }
        return result
    }

    private func larderSortPrecedes(
        _ lhsID: String, _ rhsID: String, keys: [String: LibraryEpisodeOrdering.Key], by sort: WiltedMacLarderSort
    ) -> Bool {
        let leftKey = keys[lhsID]
            ?? LibraryEpisodeOrdering.Key(id: lhsID, title: "", durationSeconds: nil, publishedAt: nil)
        let rightKey = keys[rhsID]
            ?? LibraryEpisodeOrdering.Key(id: rhsID, title: "", durationSeconds: nil, publishedAt: nil)
        return LibraryEpisodeOrdering.precedes(
            leftKey, rightKey,
            sort: WiltedMacEpisodeListOrder.librarySort(sort),
            direction: WiltedMacEpisodeListOrder.libraryDirection(sort.legacyDirection ?? larderSortDirection)
        )
    }

    /// Applies a non-custom Larder sort to the durable queue without moving the
    /// current item. The local snapshot changes first so the picker never
    /// appears to do nothing while SwiftData catches up. A request that
    /// arrives while a write is in flight updates the snapshot and nothing
    /// else: the running writer persists the newest order before it settles.
    func applyLarderSortIfNeeded() {
        guard larderSort != .custom else { return }
        let snapshot = podcastQueueIDs
        let sorted = sortedLarderEpisodeIDs(snapshot, by: larderSort)
        guard sorted != snapshot else { return }
        podcastQueueIDs = sorted
#if canImport(WiltedProducer)
        guard playback != nil, !isApplyingLarderSort else { return }
        isApplyingLarderSort = true
        Task { [weak self] in await self?.persistLarderOrder(expected: snapshot) }
#endif
    }

#if canImport(WiltedProducer)
    /// Writes the local Larder order until the store holds the newest request.
    ///
    /// Each write names the order it sorted (`expected`) and applies only while the durable
    /// queue still equals it. `isApplyingLarderSort` stays set across the refresh that follows
    /// each write, so that refresh updates the snapshot without starting a second writer. Only
    /// a changed request, never a store that disagrees with the order it was given, starts
    /// another pass. A failed write keeps the durable order, says so, and does not retry; the
    /// sort falls back to Custom so the caption names the order the list shows. A reorder that
    /// selects Custom ends the loop: the listener's order outranks the sort.
    private func persistLarderOrder(expected initial: [String]) async {
        defer { isApplyingLarderSort = false }
        var lastWritten: [String]?
        var expected = initial
        var settled: (WiltedMacLarderSort, WiltedMacLarderSortDirection)
        repeat {
            settled = (larderSort, larderSortDirection)
            while larderSort != .custom, let playback, podcastQueueIDs != lastWritten {
                let order = podcastQueueIDs
                do {
                    try await larderSortWriteHookForTesting?()
                    guard let written = try await writeLarderOrder(
                        expected: expected, ordered: order, playback: playback
                    ) else {
                        await refreshPodcastQueueState()
                        return
                    }
                    lastWritten = written
                    expected = written
                } catch {
                    // A failed write owns only the request it tried. The latest
                    // picker change still has to be saved against the same order.
                    if settled != (larderSort, larderSortDirection), larderSort != .custom {
                        settled = (larderSort, larderSortDirection)
                        continue
                    }
                    podcastOperationMessage = "The Larder order could not be saved."
                    larderSort = .custom
                    await refreshPodcastQueueState()
                    return
                }
            }
            await refreshPodcastQueueState()
        } while settled != (larderSort, larderSortDirection)
    }

    /// Writes a calculated order against the snapshot it was sorted from. A store whose queue
    /// no longer equals `expected` answers `.stale`; under a calculated sort the order is then
    /// sorted once more from the fresh durable queue (shown at once) and written against that.
    /// Returns the order the store now holds, or nil when the write was refused.
    func writeLarderOrder(
        expected: [String], ordered: [String], playback: PlaybackController
    ) async throws -> [String]? {
        var expected = expected
        var ordered = ordered
        for attempt in 0..<2 {
            guard let expectedIDs = try? expected.map({ try ItemID(rawValue: $0) }),
                  let orderedIDs = try? ordered.map({ try ItemID(rawValue: $0) }) else { return nil }
            let result: PodcastQueueMoveResult = Set(expected) == Set(ordered) && expected.count == ordered.count
                ? try await playback.replacePodcastQueueOrder(expected: expectedIDs, ordered: orderedIDs)
                : .notApplicable(.stale)
            switch result {
            case .moved(let durable): return durable.map(\.rawValue)
            case .unchanged: return ordered
            case .notApplicable(let reason):
                guard reason == .stale, attempt == 0, larderSort != .custom, let store else { return nil }
                expected = try await store.podcastQueueState().episodeIDs.map(\.rawValue)
                ordered = sortedLarderEpisodeIDs(expected, by: larderSort)
                podcastQueueIDs = ordered
            }
        }
        return nil
    }
#endif

    func canPlayEpisode(_ episode: WiltedMacEpisode) -> Bool {
        !hiddenEpisodeIDs.contains(episode.id) &&
            episode.retiredAt == nil &&
            episode.removalKind == nil &&
            episode.downloadState == .completed &&
            episode.preparationState.isPrepared &&
            episode.isReadyMediaAvailable
    }

    func canAddEpisodeToLarder(_ episode: WiltedMacEpisode) -> Bool {
        !isCloudLarderEpisode(episode.id) && canPlayEpisode(episode)
            && currentPodcastEpisodeID != episode.id && !podcastQueueIDs.contains(episode.id)
    }

    /// Prepared podcast rows in the same newest/oldest order the Larder uses.
    /// This is intentionally independent of the current search or scope: the
    /// bulk Larder action is a queue operation over the whole Larder, not just
    /// the rows currently visible through a filter.
    var readyToPlayEpisodes: [WiltedMacEpisode] {
        Self.sortedLarderEpisodes(
            larderVisibleEpisodes.filter { canPlayEpisode($0) },
            by: feedsSort
        )
    }

    /// The exact set the Larder bulk action may append: prepared, not current,
    /// and absent from the durable queue already. Keeping this predicate in
    /// the model makes the disabled state and the mutation share one answer.
    var preparedEpisodesReadyForLarder: [WiltedMacEpisode] {
        readyToPlayEpisodes.filter(canAddEpisodeToLarder)
    }

    static func isEligibleForPreparation(_ episode: WiltedMacEpisode) -> Bool {
        guard episode.downloadState == .completed else { return false }
        switch episode.preparationState {
        case .notPrepared, .failed: return true
        case .preparing, .prepared: return false
        }
    }

    var hasCurrentPlayback: Bool { currentArticle != nil || currentEpisode != nil }

    /// Whether the finished-with-it press has nothing left to do.
    ///
    /// The written record is only half of what the press does: it also retires
    /// the episode from the Larder, and the two come apart in ways the record
    /// alone cannot see. A completion written before retirement existed, a
    /// dismissal that failed after the completion stuck, and a completion
    /// synced from iPhone all leave an episode marked finished and still on
    /// the shelf. Disabling on the record alone turned the only control that
    /// could finish the job into a dead end, so it takes both.
    ///
    /// Articles settle on the record: they have no Larder retirement to wait
    /// for. An episode already gone from `episodes` has no `currentEpisode`
    /// either, so the retired case reads as settled through the same guard.
    var playbackCompletionIsSettled: Bool {
        guard playbackCompleted else { return false }
        guard isPodcastPlayback, let episode = currentEpisode else { return true }
        return hiddenEpisodeIDs.contains(episode.id) || episode.retiredAt != nil
    }

    /// The previous queued episode before the current one that satisfies `canPlayEpisode`.
    /// Walks backward through `podcastQueueIDs` and selects the nearest earlier episode
    /// that can actually be played.
    func previousEligiblePodcastQueueEpisode() -> WiltedMacEpisode? {
        guard isPodcastPlayback, let currentPodcastEpisodeID,
              let index = podcastQueueIDs.firstIndex(of: currentPodcastEpisodeID),
              index > podcastQueueIDs.startIndex else { return nil }
        for id in podcastQueueIDs[..<index].reversed() {
            guard let candidate = episodes.first(where: { $0.id == id }),
                  canPlayEpisode(candidate) else { continue }
            return candidate
        }
        return nil
    }

    var canSelectPreviousEpisode: Bool {
        if playlistSessionIsCurrent { return canStepPlaylistPrevious }
        return previousEligiblePodcastQueueEpisode() != nil
    }

    /// The next queued episode after the current one that satisfies `canPlayEpisode`.
    /// Walks forward through `podcastQueueIDs` and selects the first later episode
    /// that can actually be played.
    func nextEligiblePodcastQueueEpisode() -> WiltedMacEpisode? {
        guard isPodcastPlayback, let currentPodcastEpisodeID,
              let index = podcastQueueIDs.firstIndex(of: currentPodcastEpisodeID) else { return nil }
        let nextIndex = podcastQueueIDs.index(after: index)
        guard nextIndex < podcastQueueIDs.endIndex else { return nil }
        for id in podcastQueueIDs[nextIndex...] {
            guard let candidate = episodes.first(where: { $0.id == id }),
                  canPlayEpisode(candidate) else { continue }
            return candidate
        }
        return nil
    }

    var canSelectNextEpisode: Bool {
        if playlistSessionIsCurrent { return canStepPlaylistNext }
        return nextEligiblePodcastQueueEpisode() != nil
    }

    var canCancelPreparation: Bool { preparation?.cancellable == true }

    /// The player's one-line status, matching the listener's status channel so
    /// the same condition reads the same way on both platforms. Never color
    /// alone: the tone accompanies this text rather than replacing it.
    /// A pending command or its failure outranks the idle and resting states
    /// in every player, so a press is answered before any audio is.
    var playbackStatusMessage: String {
        if let pending = playbackCommands.pending { return pending.message }
        if isAutomaticAdvancing { return "Loading next episode…" }
        if let failure = playbackCommands.failure { return failure.message }
        if !hasCurrentPlayback { return "Nothing is playing" }
        if let playbackError { return playbackError }
        if isPlaying { return "Playing" }
        if isNowPlaying { return "Paused" }
        return "Ready"
    }

    var playbackStatusTone: WiltedStatusTone {
        if playbackCommands.pending != nil || isAutomaticAdvancing { return .caution }
        if playbackCommands.failure != nil || playbackError != nil { return .failure }
        if isPlaying { return .active }
        return .neutral
    }

    /// Elapsed and total, in the listener's wording.
    var playbackProgressLabel: String {
        WiltedDuration.progress(position: playbackPositionSeconds, duration: playbackDurationSeconds)
    }

    /// The spoken form of the same readout.
    var playbackProgressSpokenLabel: String {
        WiltedDuration.spokenProgress(position: playbackPositionSeconds, duration: playbackDurationSeconds)
    }

    /// Adds whatever was pasted, working out for itself which kind it is.
    ///
    /// Two boxes made the reader classify an address before pasting it, and a
    /// podcast address dropped in the article box produced a parse error rather
    /// than a subscription. The document decides instead: an unmistakable feed
    /// extension short-circuits, anything else is fetched once and sniffed.
    func addPastedLink() {
        let trimmed = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https", url.host != nil else {
            linkDraftStatus = "Enter a complete HTTPS address."
            return
        }
        advertisedFeed = nil
        linkDraftStatus = nil
        guard !fixtureMode else { addArticle(); return }

#if canImport(WiltedProducer)
        guard linkClassificationTask == nil else { return }
        linkDraftStatus = "Checking that address\u{2026}"
        linkClassificationTask = Task { [weak self] in
            guard let self else { return }
            defer { self.linkClassificationTask = nil }
            do {
                let kind = try await self.pastedLinkClassifier.classify(url)
                guard !Task.isCancelled else { self.linkDraftStatus = nil; return }
                self.linkDraftStatus = nil
                switch kind {
                case .podcastFeed:
                    self.handPodcastFeedToSubscriptions(url)
                case .article:
                    self.addArticle()
                case .articleAdvertisingFeed(let feedURL):
                    self.advertisedFeed = feedURL
                    self.addArticle()
                case .podcastCatalogShow(let show):
                    self.handPodcastFeedToSubscriptions(show.feedURL)
                }
            } catch is CancellationError {
                self.linkDraftStatus = nil
            } catch {
                self.linkDraftStatus = "Wilted could not reach that address. Check it, or retry when online."
            }
        }
#else
        addArticle()
#endif
    }

}
