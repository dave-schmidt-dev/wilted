import Foundation
import WiltedDomain
import WiltedLibrary

@MainActor
extension PlaybackController {
    public func replacePodcastQueue(_ state: PodcastQueueState) async throws {
        try await store.replacePodcastQueue(state)
    }

    public func addPodcastQueueEpisode(_ episodeID: ItemID) async throws {
        try await store.addPodcastQueueEpisode(episodeID)
    }

    public func removePodcastQueueEpisode(_ episodeID: ItemID) async throws {
        try await store.removePodcastQueueEpisode(episodeID)
    }

    public func movePodcastQueueEpisode(from source: Int, to destination: Int) async throws {
        try await store.movePodcastQueueEpisode(from: source, to: destination)
    }

    /// `listenerRateSince` is `listenerRateSerial` as the caller read it when
    /// the listener asked for the episode: a speed picked after that wins
    /// over the episode's saved speed. It defaults to the load's own start.
    public func selectPodcastQueueEpisode(
        _ episodeID: ItemID, autoplay: Bool = false, listenerRateSince: UInt64? = nil
    ) async throws {
        try await loadQueuedEpisode(episodeID, playAfterLoad: autoplay, listenerRateSince: listenerRateSince)
        try await store.addPodcastQueueEpisode(episodeID)
        try await store.setCurrentPodcastQueueEpisode(episodeID)
        podcastStateHandler?(episodeID, nil)
    }

    /// Plays an episode immediately while preserving the displaced episode's
    /// place in the listening sequence. This is the Mac "Play Now" operation;
    /// ordinary Previous/Next selection intentionally keeps its existing
    /// current-marker-only semantics.
    ///
    /// `startsIf` is asked at the moment the loaded episode would start, after
    /// the last await, so a caller that owns start intent can decline when a
    /// newer command (a Pause) arrived while the media loaded. Declining
    /// still loads the episode and moves the queue. `listenerRateSince` is as
    /// for `selectPodcastQueueEpisode`.
    public func playPodcastQueueEpisodeNow(
        _ episodeID: ItemID, listenerRateSince: UInt64? = nil, startsIf shouldStart: () -> Bool = { true }
    ) async throws {
        guard try await isEpisodeEligible(episodeID) else {
            try checkMediaLease(episodeID)
            recoverableFault = .podcastMediaUnavailable(episodeID)
            throw PlaybackControllerError.podcastMediaUnavailable(episodeID)
        }
        let state = try await store.podcastQueueState()
        if state.currentEpisodeID == episodeID {
            if itemID == episodeID, loadedIsPodcastEpisode {
                if !backend.isPlaying, shouldStart() { try play() }
            } else {
                try await loadQueuedEpisode(
                    episodeID, playAfterLoad: true, listenerRateSince: listenerRateSince, startsIf: shouldStart)
            }
            podcastStateHandler?(episodeID, nil)
            return
        }

        // Persist the outgoing playhead before loading another episode. The
        // queue itself is not touched until the target media loads, so a
        // missing or unreadable target leaves its durable order and current
        // identity intact.
        if itemID == state.currentEpisodeID, currentRevision != nil {
            try await checkpoint()
        }
        try await loadQueuedEpisode(
            episodeID, playAfterLoad: true, listenerRateSince: listenerRateSince, startsIf: shouldStart)

        var episodeIDs = state.episodeIDs
        episodeIDs.removeAll { $0 == episodeID }
        if let current = state.currentEpisodeID,
           let currentIndex = episodeIDs.firstIndex(of: current) {
            // "Play Now" inserts at the current slot. The interrupted episode
            // remains immediately after it, so Next resumes what was playing
            // instead of sending it to the target's former queue position.
            episodeIDs.insert(episodeID, at: currentIndex)
        } else {
            episodeIDs.insert(episodeID, at: episodeIDs.startIndex)
        }
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: episodeIDs,
            currentEpisodeID: episodeID
        ))
        podcastStateHandler?(episodeID, nil)
    }

    /// Resolves the first eligible episode before `anchorID` (or current episode)
    /// by walking backward through the queued episode IDs.
    public func previousEligibleEpisodeID(before anchorID: ItemID? = nil) async throws -> ItemID? {
        let state = try await store.podcastQueueState()
        let activeID = anchorID ?? state.currentEpisodeID ?? itemID
        let endIndex: Int
        if let activeID, let idx = state.episodeIDs.firstIndex(of: activeID) {
            endIndex = idx
        } else if let currentIndex = state.currentIndex {
            endIndex = currentIndex
        } else {
            return nil
        }
        guard endIndex > state.episodeIDs.startIndex else { return nil }
        let sameEpisode = Set(try await store.logicalEpisodeIDs(activeID.map { [$0] } ?? []))
        for candidate in state.episodeIDs[..<endIndex].reversed() where !sameEpisode.contains(candidate) {
            if try await isEpisodeEligible(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Selects the first eligible queue item before the current episode, if one exists.
    @discardableResult
    public func selectPreviousPodcastQueueEpisode(autoplay: Bool = true) async throws -> Bool {
        guard let previous = try await previousEligibleEpisodeID() else { return false }
        try await selectPodcastQueueEpisode(previous, autoplay: autoplay)
        return true
    }

    /// Whether an episode satisfies playback eligibility. If the store records
    /// a durable removal (retirement or dismissal), the episode is ineligible
    /// until restored. Otherwise, an external predicate is consulted if
    /// provided, or the store is checked for a ready revision and valid
    /// preparation outcome.
    public func isEpisodeEligible(_ episodeID: ItemID) async throws -> Bool {
        if try await store.retiredAt(for: episodeID) != nil {
            return false
        }
        if try await store.removalKind(for: episodeID) != nil {
            return false
        }
        if let episodeEligibilityPredicate {
            return await episodeEligibilityPredicate(episodeID)
        }
        guard let stored = try await store.readyRevision(for: episodeID) else {
            return false
        }
        if let outcome = try await store.preparationOutcome(for: episodeID, revisionID: stored.revision.revisionID) {
            return outcome.eligibility != .invalid
        }
        return false
    }

    /// Resolves the first eligible episode after `anchorID` (or current episode)
    /// by walking forward through the queued episode IDs.
    public func nextEligibleEpisodeID(after anchorID: ItemID? = nil) async throws -> ItemID? {
        let state = try await store.podcastQueueState()
        let activeID = anchorID ?? state.currentEpisodeID ?? itemID
        let startIndex: Int
        if let activeID, let idx = state.episodeIDs.firstIndex(of: activeID) {
            startIndex = state.episodeIDs.index(after: idx)
        } else if let currentIndex = state.currentIndex {
            startIndex = state.episodeIDs.index(after: currentIndex)
        } else {
            startIndex = state.episodeIDs.startIndex
        }
        guard startIndex < state.episodeIDs.endIndex else { return nil }
        let sameEpisode = Set(try await store.logicalEpisodeIDs(activeID.map { [$0] } ?? []))
        for candidate in state.episodeIDs[startIndex...] where !sameEpisode.contains(candidate) {
            if try await isEpisodeEligible(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Selects the first eligible queue item after the current episode, if one exists.
    @discardableResult
    public func selectNextPodcastQueueEpisode(autoplay: Bool = true) async throws -> Bool {
        guard let next = try await nextEligibleEpisodeID() else { return false }
        let state = try await store.podcastQueueState()

        // Keep the outgoing checkpoint recoverable until the successor is
        // actually open. In particular, a playhead parked at the final frame
        // is still resumable when the successor cannot load; pressing Next is
        // not evidence that the outgoing episode was completed.
        if itemID == state.currentEpisodeID, currentRevision != nil {
            try await checkpoint(markCompletedAtEnd: false)
        }
        let completion = manualNextCompletionCandidate(currentQueueItem: state.currentEpisodeID)
        let skipped = manualNextSkip(currentQueueItem: state.currentEpisodeID)

        // Loading precedes both the durable queue move and the completion
        // write. A missing or corrupt successor therefore leaves the current
        // item, its queue identity, and its resumable checkpoint intact.
        try await loadQueuedEpisode(next, playAfterLoad: autoplay)
        if let skipped { recordManualNextSkip(skipped) }
        try await store.addPodcastQueueEpisode(next)
        try await store.setCurrentPodcastQueueEpisode(next)
        if let completion {
            try await persistManualNextCompletion(completion)
            podcastCompletionHandler?(completion.itemID)
        }
        podcastStateHandler?(next, nil)
        return true
    }
}
