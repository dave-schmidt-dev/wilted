import Foundation
import Observation
import AppKit
import os

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedProducer
import WiltedLibrary
#endif

#if WILTED_CLOUDKIT_LIVE
import CloudKit
#endif

extension WiltedMacModel {
    /// Whether the reader has started an episode: a saved position, a
    /// finished-by-hand record, or it is the one playing right now. The one
    /// definition `skipEpisode` guards on and the row's label reads.
    func hasStartedEpisode(_ episode: WiltedMacEpisode) -> Bool {
        episode.isPlayed || episode.playbackSeconds > 0 || currentPodcastEpisodeID == episode.id
    }

    /// The header passes its rendered snapshot, after filtering and lifting rows into Active work.
    func clearLarderGroup(_ section: WiltedMacLarderSection) {
#if canImport(WiltedProducer)
        guard section.statusGroup != nil, !section.items.isEmpty, !isSearchingLarder,
              !isClearingLarderGroup, !isClosingTemporaryState, let store else { return }
        let podcasts = section.podcasts
        let candidates = completionCandidates(for: podcasts)
        let books = section.books
        let articles = section.articles
        let bookIDs = Set(books.map(\.id))
        isClearingLarderGroup = true
        if !candidates.isEmpty { projectEpisodeCompletions(candidates) }
        if !bookIDs.isEmpty { podcastQueueIDs.removeAll { bookIDs.contains($0) } }
        if articles.count == section.items.count {
            podcastOperationMessage = articles.count == 1 ? "Deleting 1 article…" : "Deleting \(articles.count) articles…"
        } else if section.items.count != podcasts.count {
            podcastOperationMessage = "Removing all \(section.items.count) in \(section.title) from Larder…"
        }
        trackSubscriptionWrite { [weak self] in
            guard let self else { return }
            defer { self.isClearingLarderGroup = false }
            var failed = 0
            var deleted = 0
            for book in books {
                do {
                    try await self.larderSortWriteHookForTesting?()
                    try await store.removePodcastQueueEpisode(ItemID(rawValue: book.id))
                    if self.currentPodcastEpisodeID == book.id { await self.stopPlaybackForRemovedEpisode() }
                } catch { failed += 1 }
            }
            for article in articles {
                do {
                    if try await self.commitArticleRemoval(article) { deleted += 1 }
                } catch { failed += 1 }
            }
            if !bookIDs.isEmpty { await self.refreshPodcastQueueState() }
            var completed: Set<String> = []
            if !candidates.isEmpty {
                completed = await self.persistEpisodeCompletions(candidates, store: store, at: nil,
                    localNow: self.manualCompletionNow(), displayed: podcasts)
            }
            failed += podcasts.filter { !completed.contains($0.id) }.count
            if failed > 0 {
                self.podcastOperationMessage = "Removed \(section.items.count - failed) of \(section.items.count) from Larder. \(failed) could not be removed."
            } else if !articles.isEmpty || !books.isEmpty {
                // The receipt toast describes only the podcasts it can restore.
                var results: [String] = []
                if !bookIDs.isEmpty { results.append("Removed \(bookIDs.count) from the queue.") }
                if deleted > 0 { results.append("Deleted \(deleted) \(deleted == 1 ? "article" : "articles").") }
                self.podcastOperationMessage = results.isEmpty ? nil : results.joined(separator: " ")
            }
        }
#endif
    }

    /// Validate both ends against the current presentation, never drag-time
    /// offsets. The existing durable move still resolves every linked member.
    var movableQueueIDs: [String] {
        queuePresentation.primarySections(filter: larderFilter).flatMap(\.episodes).map(\.id)
    }

    @discardableResult
    func dropVisibleQueueRows(_ payload: [String], before id: String?) -> Bool {
        let visible = Set(movableQueueIDs)
        guard payload.allSatisfy(visible.contains), id.map(visible.contains) ?? true else { return false }
        return dropLarderEpisodes(payload, before: id)
    }

    func moveVisibleQueueRow(_ id: String, by offset: Int) {
        let rows = movableQueueIDs
        guard let source = rows.firstIndex(of: id), offset == -1 || offset == 1,
              rows.indices.contains(source + offset) else { return }
        if offset < 0 {
            _ = moveLarderEpisode(id, before: rows[source - 1])
        } else {
            startLarderReorder(moving: id, after: rows[source + 1])
        }
    }

    /// The one drop entry point for the Larder: a row passes its own ID, the
    /// strip after the last row passes nil. A drop is accepted only when every
    /// payload is a queued episode (or a group with a queued member) and they
    /// name one episode (the row's drag vends exactly one); arbitrary text,
    /// unknown IDs and mixed payloads are refused with the order untouched.
    @discardableResult
    func dropLarderEpisodes(_ payload: [String], before destinationID: String?) -> Bool {
        let dragged = Set(payload)
        guard dragged.count == 1, let draggedID = dragged.first,
              !logicalMemberIDs(draggedID).isDisjoint(with: podcastQueueIDs) else { return false }
        guard let destinationID else { return moveLarderEpisodeToEnd(draggedID) }
        return moveLarderEpisode(draggedID, before: destinationID)
    }

    /// Requests a move of a durable entry (every queued member of its group) before another.
    /// Returns false for a payload that is not one of the Larder's episodes or a destination
    /// that is the entry itself, so the drop handler can refuse it rather than claiming a move
    /// that was never requested. True means the move was started: the order and `.custom` show
    /// at once and the durable move is awaited in `reorderLarder`'s steps.
    @discardableResult
    func moveLarderEpisode(_ episodeID: String, before destinationID: String) -> Bool {
        let members = logicalMemberIDs(episodeID)
        let destinations = logicalMemberIDs(destinationID)
        guard members.isDisjoint(with: destinations),
              !members.isDisjoint(with: podcastQueueIDs),
              !destinations.isDisjoint(with: podcastQueueIDs) else { return false }
        // Land after whatever precedes the destination once the movers leave their places.
        let rest = podcastQueueIDs.filter { !members.contains($0) }
        guard let first = rest.firstIndex(where: destinations.contains) else { return false }
        return startLarderReorder(moving: episodeID, after: first > 0 ? rest[first - 1] : nil)
    }

    /// Requests a move of a durable entry to the end: the tail strip below the last row.
    @discardableResult
    func moveLarderEpisodeToEnd(_ episodeID: String) -> Bool {
        let members = logicalMemberIDs(episodeID)
        guard !members.isDisjoint(with: podcastQueueIDs),
              let last = podcastQueueIDs.last(where: { !members.contains($0) }) else { return false }
        return startLarderReorder(moving: episodeID, after: last)
    }

    /// Moves a row one or more visible rows earlier (negative) or later. The anchor is the
    /// visible neighbour row, so hidden entries and the playing episode are skipped and never
    /// become the destination.
    func moveLarderEpisode(_ episodeID: String, by offset: Int) {
        let rows = larderUpcomingEpisodeIDs
        guard offset != 0,
              let source = rows.firstIndex(of: episodeID) ?? rows.firstIndex(of: logicalRepresentativeID(episodeID))
        else { return }
        let target = source + offset
        guard rows.indices.contains(target) else { return }
        let anchor: String? = offset < 0 ? (target > 0 ? rows[target - 1] : nil) : rows[target]
        startLarderReorder(moving: episodeID, after: anchor)
    }

    /// The insertion index a drop is asking for in post-removal terms: `destination` is the index
    /// of the row the dragged episode lands before, or the queue's count for the tail strip.
    static func larderInsertionIndex(source: Int, destination: Int) -> Int {
        source < destination ? destination - 1 : destination
    }

    /// Shows the reorder now and starts its awaited durable move. Always true: the caller has
    /// already validated the payload.
    @discardableResult
    private func startLarderReorder(moving: String, after anchor: String?) -> Bool {
#if canImport(WiltedProducer)
        let ticket = beginLarderReorder(moving: moving, after: anchor)
        Task { [weak self] in _ = await self?.finishLarderReorder(ticket) }
#else
        larderSort = .custom
#endif
        return true
    }

#if canImport(WiltedProducer)
    /// One accepted Larder reorder: what to ask the store.
    struct LarderReorderTicket {
        let moving: [ItemID]
        let anchors: [ItemID]?
        /// The phone reorder's begun receipt, which the store marks in the move's own save.
        var receiptMarker: DecisionReorderMarker?
    }

    /// What a reorder came to: the store's answer, or a failure to reach or save to the store.
    /// A failure is not a queue precondition failing, so callers can tell them apart.
    enum LarderReorderOutcome: Equatable {
        case result(PodcastQueueMoveResult)
        case failed

        /// The same answer in the phone-intent host's vocabulary.
        var moveOutcome: WiltedMacQueueMoveOutcome {
            switch self {
            case .result(let result): .result(result)
            case .failed: .failed
            }
        }
    }

    /// The awaited Larder reorder for callers that only need the store's answer: a failure
    /// answers `.notApplicable(.stale)`. The phone path uses `reorderLarderOutcome`.
    func reorderLarder(moving: String, after: String?) async -> PodcastQueueMoveResult {
        switch await reorderLarderOutcome(moving: moving, after: after) {
        case .result(let result): result
        case .failed: .notApplicable(.stale)
        }
    }

    /// The one awaited Larder reorder: moves every queued member of `moving`'s group after the
    /// last queued member of `after`'s group (the head when `after` is nil) in one durable save.
    /// The `.custom` sort and the optimistic order show at once (W-INV-040); the call awaits the
    /// store, adopts the order it returns, and restores the sort and order from before the run of
    /// overlapping reorders when every one of them was refused.
    func reorderLarderOutcome(
        moving: String, after: String?, receiptMarker: DecisionReorderMarker? = nil
    ) async -> LarderReorderOutcome {
        await finishLarderReorder(beginLarderReorder(moving: moving, after: after, receiptMarker: receiptMarker))
    }

    /// The synchronous half of `reorderLarder`: sets `.custom` and the optimistic order, fences
    /// older queue refreshes, and marks the reorder in flight until `finishLarderReorder`.
    func beginLarderReorder(moving: String, after: String?, receiptMarker: DecisionReorderMarker? = nil) -> LarderReorderTicket {
        let movers = logicalMemberIDs(moving)
        let anchors = after.map(logicalMemberIDs)
        let ticket = LarderReorderTicket(
            moving: Self.itemIDs(movers), anchors: anchors.map(Self.itemIDs), receiptMarker: receiptMarker)
        if larderReorderInFlight == 0 {
            larderReorderBaseline = (larderSort, podcastQueueIDs)
            larderReorderRunLanded = false
        }
        // A reorder is an explicit custom order. Leaving a calculated sort selected would
        // immediately redraw the listener's manual move away.
        larderSort = .custom
        if let order = Self.larderOrder(
            podcastQueueIDs, moving: movers, after: anchors, current: currentPodcastEpisodeID) {
            podcastQueueIDs = order
        }
        podcastQueueRefreshGeneration &+= 1
        larderReorderInFlight += 1
        playbackOperationStatus = "Reordering Larder…"
        return ticket
    }

    /// The awaited half of `reorderLarder`.
    func finishLarderReorder(_ ticket: LarderReorderTicket) async -> LarderReorderOutcome {
        var outcome: LarderReorderOutcome = .result(.notApplicable(.notQueued))
        if !ticket.moving.isEmpty {
            do {
                try await larderSortWriteHookForTesting?()
                guard let playback else { throw PodcastQueueMoveUnavailable() }
                outcome = .result(try await playback.movePodcastQueueEntries(
                    ticket.moving, afterAny: ticket.anchors, receiptMarker: ticket.receiptMarker))
            } catch {
                outcome = .failed
            }
        }
        larderReorderInFlight -= 1
        // Refreshes that read before this move landed must not publish after it.
        podcastQueueRefreshGeneration &+= 1
        let settled = larderReorderInFlight == 0
        let refused: Bool
        switch outcome {
        case .result(.moved(let order)):
            larderReorderRunLanded = true
            refused = false
            if settled { podcastQueueIDs = order.map(\.rawValue) }
        case .result(.unchanged):
            larderReorderRunLanded = true
            refused = false
        case .result(.notApplicable), .failed:
            refused = true
        }
        // Restore only when every overlapping move failed; otherwise the durable order stands.
        // A sort the listener chose while the moves were in flight supersedes the baseline.
        if settled, refused, !larderReorderRunLanded, larderSort == .custom,
           let baseline = larderReorderBaseline {
            podcastQueueIDs = baseline.order
            larderSort = baseline.sort
        }
        if settled { larderReorderBaseline = nil }
        if settled { await refreshPodcastQueueState() }
        if refused {
            playbackOperationStatus = outcome == .failed
                ? "The Larder order could not be saved."
                : "The Larder changed; nothing was moved."
        } else if settled {
            playbackOperationStatus = nil
        }
        return outcome
    }

    private struct PodcastQueueMoveUnavailable: Error {}

    private nonisolated static func itemIDs(_ raw: Set<String>) -> [ItemID] {
        raw.sorted().compactMap { try? ItemID(rawValue: $0) }
    }

    /// The order the list shows while the durable move runs, or nil when the move cannot be
    /// previewed from this snapshot (the store then decides alone).
    nonisolated static func larderOrder(
        _ queue: [String], moving: Set<String>, after anchors: Set<String>?, current: String?
    ) -> [String]? {
        let movers = queue.filter { moving.contains($0) }
        guard !movers.isEmpty else { return nil }
        if let current, moving.contains(current) { return nil }
        var rest = queue.filter { !moving.contains($0) }
        let insertion: Int
        if let anchors {
            guard anchors.isDisjoint(with: moving),
                  let last = rest.lastIndex(where: { anchors.contains($0) }) else { return nil }
            insertion = last + 1
        } else {
            insertion = 0
        }
        rest.insert(contentsOf: movers, at: insertion)
        return rest
    }
#endif

    // MARK: - Articles and books in the Larder list

    /// The group an article sits in: Ready once it has audio. One still synthesizing has no lifecycle
    /// group; the presentation lifts it into Active work.
    nonisolated static func larderGroup(for article: WiltedMacArticle) -> WiltedMacLarderGroup? {
        article.isReady ? .playable : nil
    }

    /// The feed-grouping heading of a row: the show, the article's source, or Audiobooks.
    nonisolated static func larderFeedTitle(for item: WiltedMacLibraryItem) -> String {
        switch item {
        case .episode(let value): value.feedTitle
        case .article(let value): value.source
        case .audiobook: "Audiobooks"
        }
    }

    /// The articles the kind filter and the search admit, before the group chip.
    var larderKindArticles: [WiltedMacArticle] {
        larderKind.includesArticles ? larderSearchArticleResults : []
    }

    /// The articles one group shows. Only Ready holds articles; the others hold none.
    func larderArticles(in group: WiltedMacLarderGroup) -> [WiltedMacArticle] {
        larderKindArticles.filter { Self.larderGroup(for: $0) == group }
    }

    /// The rows one group renders: its episodes and books, then its articles. The display step orders
    /// them (an article has no queue position).
    func larderItems(in group: WiltedMacLarderGroup) -> [WiltedMacLibraryItem] {
        larderEpisodes(in: group).map(WiltedMacLibraryItem.init(episode:))
            + larderArticles(in: group).map(WiltedMacLibraryItem.article)
    }

    /// Every row the list shows under the kind filter, search and group chip.
    var larderFilteredItems: [WiltedMacLibraryItem] {
        let episodes = larderFilteredEpisodes.map(WiltedMacLibraryItem.init(episode:))
        let articles = larderKindArticles.filter { article in
            larderFilter.map { Self.larderGroup(for: article) == $0 } ?? true
        }
        return episodes + articles.map(WiltedMacLibraryItem.article)
    }

    /// The count a group chip shows, or the All chip when `group` is nil, counted from the same rows the
    /// list draws so a chip can never label a list it does not match.
    func larderItemCount(in group: WiltedMacLarderGroup?) -> Int {
        guard let group else { return larderSearchResults.count + larderKindArticles.count }
        return larderEpisodes(in: group).count + larderArticles(in: group).count
    }

    func setPlaybackRate(_ value: Double) {
        playbackRate = Self.clampPlaybackRate(value)
        preferences.set(playbackRate, forKey: Self.playbackRatePreferenceKey)
#if canImport(WiltedProducer)
        playback?.defaultRate = Float(playbackRate)
        playback?.setListenerRate(Float(playbackRate))
        rescheduleSeamMarker()
        guard let id = speedSaveTarget else { return }
        // The live speed above stays in force whatever the save does; the
        // save reports on its own status line, scoped to this episode.
        savePlaybackSpeed(playbackRate, for: id)
#else
        rescheduleSeamMarker()
#endif
    }

    func setPlaybackVolume(_ value: Double) {
        playbackVolume = min(max(value, 0), 1)
#if canImport(WiltedProducer)
        playback?.setVolume(Float(playbackVolume))
#endif
    }

    /// The slider follows the drag at once; the audio moves in the seek
    /// command and its checkpoint is written behind it (W-INV-040).
    func scrub(to value: Double) {
        guard value.isFinite else { return }
        if let episodeID = currentPodcastEpisodeID,
           let row = episodes.firstIndex(where: { $0.id == episodeID }) {
            episodes[row].selectedPodcastChapterIndex = nil
        }
        playbackPositionSeconds = min(max(value, 0), max(0, playbackDurationSeconds))
#if canImport(WiltedProducer)
        // A scrub is exactly the jump the system cannot extrapolate, and a
        // short one is inside the drift tolerance, so it publishes the jump.
        seekPlayback(publishesJump: true, shows: playbackPositionSeconds) { _ in value }
#endif
    }

    /// Republishes elapsed/total from the controller.
    ///
    /// `PlaybackController` advances its own position, but nothing observed it
    /// while audio ran, so the producer's readout would freeze at the loaded
    /// value. The player view drives this on a one-second cadence, matching
    /// the listener's `refreshNowPlayingReadout`. A caller that is about to
    /// force its own publish passes `shouldPublishNowPlaying: false`, so the
    /// widget is not handed an intermediate state first.
    func refreshPlaybackReadout(
        shouldPublishNowPlaying: Bool = true,
        preservingSeamDeadline: Bool = false
    ) {
#if canImport(WiltedProducer)
        guard let playback else {
            playbackReadoutClock?.readoutRefreshed()
            return
        }
        playbackDurationSeconds = playback.durationSeconds
        // The live engine read, not the checkpointed one. `positionSeconds`
        // only moves on load, seek, and checkpoint, so polling it left the
        // readout frozen between transport presses. A scrub whose seek has
        // not run yet keeps showing where the person dragged.
        playbackPositionSeconds = shownSeekSeconds
            ?? min(max(0, playback.livePositionSeconds), max(0, playback.durationSeconds))
        isPlaying = playback.liveIsPlaying
        playbackCompleted = playback.completed
        playbackRate = Double(playback.playbackRate)
#endif
        updateCurrentLibraryPlaybackProjection()
        // The one funnel every transport and the player's timer already goes
        // through, so the system readout cannot drift from the on-screen one.
        if shouldPublishNowPlaying { publishNowPlaying() }
        rescheduleSeamMarker(preservingDeadline: preservingSeamDeadline)
#if canImport(WiltedProducer)
        playbackReadoutClock?.readoutRefreshed()
#endif
    }

    /// Replaces the one pending marker with one based on the engine's live state.
    /// The wake-time check below makes a seek or pause harmless even between
    /// the player view's one-second readouts.
    func rescheduleSeamMarker(preservingDeadline: Bool = false) {
        if preservingDeadline, seamMarkerClock.task != nil { return }
        cancelSeamMarker()

        guard isPodcastPlayback, let episode = currentEpisode else { return }
#if canImport(WiltedProducer)
        let position = playback?.livePositionSeconds ?? playbackPositionSeconds
        let isPlaying = playback?.liveIsPlaying ?? self.isPlaying
        let rate = Double(playback?.playbackRate ?? Float(playbackRate))
#else
        let position = playbackPositionSeconds
        let isPlaying = self.isPlaying
        let rate = playbackRate
#endif
        let effectiveLastMarked = WiltedMacSeamMarkerSchedule.effectiveLastMarked(
            lastMarkedSeam, episodeID: episode.id, position: position
        )
        if effectiveLastMarked == nil {
            lastMarkedSeam = nil
        }
        let revisionKey = WiltedMacSeamMarkerSchedule.revisionKey(
            episodeID: episode.id, revisionID: playback?.revisionID?.rawValue)
        guard let marker = WiltedMacSeamMarkerSchedule.next(
            seams: currentRemovedSpans.map(\.preparedSeconds),
            position: position,
            rate: rate,
            isPlaying: isPlaying,
            enabled: marksRemovedAds || (playback?.interruptionsEnabled == true),
            lastMarked: effectiveLastMarked,
            processedSeams: adBreakTracker.processedSeams(for: revisionKey)
        ) else { return }

        pendingSeamMarkerForTesting = marker.seam
        seamMarkerScheduleCountForTesting += 1
        let episodeID = episode.id
        let seamGeneration = seamMarkerClock.generation
        let continuityGeneration = playback?.seamContinuityGeneration
        let clockNow = seamMarkerClock.now
        let sleepOverride = seamMarkerClock.sleepOverride
        let scheduledAt = clockNow()
        seamMarkerClock.task = Task { [weak self] in
            do {
                if let sleepOverride {
                    await sleepOverride(marker.delay)
                } else {
                    try await Task.sleep(for: .seconds(marker.delay))
                }
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            guard self.seamMarkerClock.generation == seamGeneration else { return }
            guard self.currentPodcastEpisodeID == episodeID else {
                self.rescheduleSeamMarker()
                return
            }
#if canImport(WiltedProducer)
            let livePosition = self.playback?.livePositionSeconds ?? self.playbackPositionSeconds
            let liveIsPlaying = self.playback?.liveIsPlaying ?? self.isPlaying
            let volume = self.playback?.backend.volume ?? Float(self.playbackVolume)
            let liveRate = Double(self.playback?.playbackRate ?? Float(self.playbackRate))
            let liveRevisionKey = WiltedMacSeamMarkerSchedule.revisionKey(
                episodeID: episodeID, revisionID: self.playback?.revisionID?.rawValue)
            let ownsContinuity = self.playback?.seamContinuityGeneration == continuityGeneration
                && self.playback?.backend.isPlaying == true
#else
            let livePosition = self.playbackPositionSeconds
            let liveIsPlaying = self.isPlaying
            let volume = Float(self.playbackVolume)
            let liveRate = self.playbackRate
            let liveRevisionKey = revisionKey
            let ownsContinuity = true
#endif
            let elapsed = clockNow().timeIntervalSince(scheduledAt)
            let validPlaybackRun = ownsContinuity && liveRevisionKey == revisionKey && liveRate == rate
            let continuousCrossing = validPlaybackRun
                && WiltedMacSeamMarkerSchedule.crossedDuringScheduledWake(
                    from: position, to: livePosition, seam: marker.seam, scheduledDelay: marker.delay,
                    elapsed: elapsed, rate: rate)
            let firedOnTime = validPlaybackRun && WiltedMacSeamMarkerSchedule.shouldFire(
                seam: marker.seam, livePosition: livePosition, isPlaying: liveIsPlaying
            )
            if liveIsPlaying, (firedOnTime || continuousCrossing) {
                let crossedSeams = WiltedMacSeamMarkerSchedule.crossedSeams(
                    currentRemovedSpans.map(\.preparedSeconds), from: position, to: livePosition)
                self.lastMarkedSeam = (episodeID, marker.seam)
                let startedBatch = self.playback?.interruptionsEnabled == true
                    ? self.playback?.adBreakReached() == true : false
                if self.playback?.interruptionsEnabled == true {
                    for seam in Set(crossedSeams + [marker.seam]) {
                        self.adBreakTracker.markProcessed(seam, for: revisionKey)
                    }
                }
                if self.marksRemovedAds && !startedBatch && firedOnTime {
                    self.seamMarkerOutput.play(volume: volume)
                }
            }
            self.rescheduleSeamMarker()
        }
    }

    func cancelSeamMarker() {
        seamMarkerClock.generation = UUID()
        seamMarkerClock.task?.cancel()
        seamMarkerClock.task = nil
        pendingSeamMarkerForTesting = nil
    }

    /// Keeps the outgoing row current when playback moves to another item.
    /// The live total overlays the active playhead; this retained projection
    /// prevents that progress from disappearing as soon as the overlay moves.
    private func updateCurrentLibraryPlaybackProjection() {
        guard isNowPlaying, currentListenNextStory == nil, let id = loadedPlaybackItemID else { return }
        let position = min(max(0, playbackPositionSeconds), max(0, playbackDurationSeconds))
        if let index = episodes.firstIndex(where: { $0.id == id }) {
            if episodes[index].playbackSeconds != position {
                episodes[index].playbackSeconds = position
                playbackProjectionWriteCountForTesting += 1
            }
            if episodes[index].isPlayed != playbackCompleted {
                episodes[index].isPlayed = playbackCompleted
                playbackProjectionWriteCountForTesting += 1
            }
        } else if let index = articles.firstIndex(where: { $0.id == id }) {
            if articles[index].playbackSeconds != position {
                articles[index].playbackSeconds = position
                playbackProjectionWriteCountForTesting += 1
            }
            if articles[index].isPlayed != playbackCompleted {
                articles[index].isPlayed = playbackCompleted
                playbackProjectionWriteCountForTesting += 1
            }
        }
    }

    /// The controller changes identity only after a load succeeds. Selection
    /// changes earlier so the destination can render immediately, but it must
    /// never receive the previous item's live position when that load fails.
    private var loadedPlaybackItemID: String? {
#if canImport(WiltedProducer)
        if let id = playback?.itemID?.rawValue { return id }
#endif
        return isPodcastPlayback ? currentPodcastEpisodeID : selectedArticleID
    }

#if canImport(WiltedProducer)
    func loadTranscript(itemID: ItemID, revisionID: RevisionID) async {
        guard playback?.itemID == itemID, playback?.revisionID == revisionID else { return }
        cancelPlaybackPresentation()
        guard let owner = playbackPresentationOwner(itemID: itemID, revisionID: revisionID) else { return }
        await readPlaybackPresentation(owner, includesCuts: false)
    }
#endif

#if canImport(WiltedProducer)
    /// The removed intervals placed on the prepared clock, in the order a
    /// listener meets them.
    nonisolated static func removedSpans(
        in timeline: PreparationStatus.PreparationTimeline
    ) -> [WiltedMacRemovedSpan] {
        timeline.removed.enumerated().map { index, removed in
            WiltedMacRemovedSpan(
                id: index,
                preparedSeconds: preparedSeam(for: removed, in: timeline),
                originalStartSeconds: removed.originalStartSeconds,
                originalEndSeconds: removed.originalEndSeconds,
                label: removed.label
            )
        }
        .sorted { $0.preparedSeconds < $1.preparedSeconds }
    }
#endif

    // MARK: - System playback integration

    /// What the system widget should show, or nil when nothing is loaded.
    ///
    /// Articles and episodes both appear. An article is spoken audio with a
    /// duration and a position exactly as an episode is, and a listener who
    /// pressed play on one expects the same media key to pause it.
    var currentNowPlayingInfo: WiltedNowPlayingInfo? {
        guard isNowPlaying else { return nil }
        let identity: (id: String, title: String, show: String, artwork: URL?)
        if let story = currentListenNextStory,
           playback?.listenNextRequestID == story.requestID {
            identity = (story.storyID, story.title, story.publisherName, nil)
        } else if let episode = currentEpisode, isPodcastPlayback {
            identity = (episode.id, episode.title, episode.feedTitle, episode.artworkURL)
        } else if let article = currentArticle {
            identity = (article.id, article.title, article.source, nil)
        } else {
            return nil
        }
        return WiltedNowPlayingInfo(
            episodeID: identity.id,
            title: identity.title,
            showTitle: identity.show,
            durationSeconds: max(0, playbackDurationSeconds),
            positionSeconds: min(max(0, playbackPositionSeconds), max(0, playbackDurationSeconds)),
            // Zero while paused. The system advances its own clock from this,
            // so reporting the resume speed of a paused episode would make the
            // widget's scrubber walk forward through silence.
            rate: isPlaying ? playbackRate : 0,
            chosenRate: playbackRate,
            isPlaying: isPlaying,
            artworkURL: identity.artwork
        )
    }

}

/// The state of a run of overlapping Larder reorders, held in one stored model property.
struct WiltedMacLarderReorderRun {
    /// Reorders whose optimistic order is shown but whose durable move has not returned. A
    /// queue refresh publishes nothing while this is above zero, so an older read cannot redraw
    /// the listener's order away (W-INV-040).
    var inFlight = 0
    /// The sort and order captured when the first overlapping reorder began, kept until the
    /// last one settles. A refused run restores from it, so a second failure cannot restore the
    /// `.custom` sort the first move already set.
    var baseline: (sort: WiltedMacLarderSort, order: [String])?
    /// Whether any reorder in the current run landed (or already matched) durably.
    var landed = false
}

extension WiltedMacModel {
    var larderReorderInFlight: Int {
        get { larderReorderRun.inFlight }
        set { larderReorderRun.inFlight = newValue }
    }
    var larderReorderBaseline: (sort: WiltedMacLarderSort, order: [String])? {
        get { larderReorderRun.baseline }
        set { larderReorderRun.baseline = newValue }
    }
    var larderReorderRunLanded: Bool {
        get { larderReorderRun.landed }
        set { larderReorderRun.landed = newValue }
    }
}
