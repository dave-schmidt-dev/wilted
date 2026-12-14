import Foundation
import WiltedDomain
import WiltedLibrary

extension LibraryAppModel {
    /// The episodes on the phone in the list order (`listOrder`) CarPlay, Siri and auto-continue share.
    var playOrderRows: [LibraryRow] {
        LibraryListing.rows(
            logicalQueued, offered: [], onPhone: logicalIDs(preparedIDs.onPhone), filter: .onPhone, query: "",
            progress: logicalProgress, finished: logicalFinished, order: listOrder)
    }

    /// An episode played to its end: remember it as played out and saved at its end (local and unsent,
    /// so the next sync publishes it even when the player has moved on), then continue if asked to.
    func episodeFinished(_ endedID: ItemID, autoPlayNext: Bool) async {
        guard let player = handoffState.player, let completion = player.naturalCompletion(after: endedID) else { return }
        // The Mac can withdraw the finished row during the cache read. Keep its show for
        // speed selection only. The destination still needs fresh queue and media checks.
        let rowAtFinish = autoPlayNext ? logicalRow(for: endedID) : nil
        playedOut[endedID] = now().addingTimeInterval(handoffState.clockOffset)
        rememberFinishedHere(endedID)
        let localSaveToken = (handoffState.localSaveTokens[endedID] ?? 0) &+ 1
        handoffState.localSaveTokens[endedID] = localSaveToken
        handoffState.unpublished[endedID] = (completion.duration, now())
        // One cache walk serves the final position and the advance's candidate snapshot; each
        // candidate's own start still looks the file up afresh.
        let walked = await cachedMediaEntries()
        if let checkpoint = await rememberOwnPosition(endedID, position: completion.duration, walked: walked,
            unless: { handoffState.localSaveTokens[endedID] != localSaveToken }),
           handoffState.localSaveTokens[endedID] == localSaveToken {
            handoffState.unpublished[endedID] = (completion.duration, checkpoint.publishedAt ?? now())
            await persistCloudPlaybackCheckpoint(checkpoint, whileCurrent: {
                handoffState.localSaveTokens[endedID] == localSaveToken
                    && handoffState.ownPositions[endedID]?.record == checkpoint
            })
        }
        // The completion was accepted above, before the first await, so it stays durable even
        // when a command arrives while the final position was being remembered: the Mac is still
        // told the episode played out. Only the advance is cancelled, and `autoContinue` does
        // that on its own.
        Task { await markPlayedOut(endedID) }
        if await startStoryAtNaturalBoundary(
            after: endedID, completion: completion, autoPlayNext: autoPlayNext) { return }
        if autoPlayNext {
            await autoContinue(after: endedID, completion: completion, walked: walked, rowAtFinish: rowAtFinish)
        }
    }

    /// Tells the Mac an episode played to its end, so it records the completion (W-INV-011). The saved
    /// position alone cannot: the file can run a few seconds short of the feed's length, which left the Mac
    /// showing "10 seconds left". It is the Mark completed intent the Larder sends, so the Mac completes the
    /// episode the way its own finish does and takes it off the Larder; one write now, the Mac's answer read by
    /// the next sync round, and an unsent one retried there. It is silent (the row changes when the Mac does,
    /// as before) and is not donated to Siri as a shortcut.
    private func markPlayedOut(_ entryID: ItemID) async {
        guard decisionContent.listening[entryID]?.isCompleted != true else { return }
        await IntentDonor.shared.withoutDonatingMark(of: entryID) {
            await decide(.markDone, entryID: entryID, requiresOffer: false, silent: true, origin: .markPlayedOut)
        }
    }

    /// Starts the next episode after `endedID` finished in the model's list order, Play order or Mac order:
    /// in Play order (or after an audiobook), walks the saved forward sequence suffix without wrapping backwards;
    /// in Mac order, reads candidate rows from the live queue minus the ended row and audiobooks.
    /// Skips completed, removed, media-ineligible, and cache-missing candidates, and every episode the
    /// listener finished on this phone, whatever its row shows (`LibraryAppModel+FinishedHere`).
    /// A candidate whose file disappears between the initial snapshot and the start's own lookup
    /// is skipped the same way, by trying the one after it. Preserves playback speed and stops
    /// cleanly when none remain. A command given meanwhile (pause, play, seek, another start)
    /// cancels it, also one still waiting on its own cache lookup: an automatic start never
    /// supersedes a pending command of the listener's.
    func autoContinue(after endedID: ItemID) async {
        guard let player = handoffState.player, let completion = player.naturalCompletion(after: endedID) else { return }
        await autoContinue(after: endedID, completion: completion)
    }

    private func autoContinue(
        after endedID: ItemID, completion: LibraryPlayer.NaturalCompletion, walked: [ItemID: CachedMedia]? = nil,
        rowAtFinish: LibraryRow? = nil
    ) async {
        guard let player = handoffState.player, player.owns(completion) else { return }
        refreshProgress()
        let endedRow = logicalRow(for: endedID) ?? logicalQueued.first { sameLogicalEpisode($0.id, endedID) }
        let isEndedAudiobook = endedRow?.kind == .audiobook
        let suffixIDs: [ItemID]
        if listOrder == .mac, !isEndedAudiobook {
            suffixIDs = playOrderRows
                .filter { !sameLogicalEpisode($0.id, endedID) && $0.kind != .audiobook }
                .map(\.id)
        } else {
            let forward = handoffState.forwardSequenceIDs
            guard let endedIndex = forward.firstIndex(where: { sameLogicalEpisode($0, endedID) }) else { return }
            suffixIDs = Array(forward[forward.index(after: endedIndex)...])
        }
        guard !suffixIDs.isEmpty else { return }

        let cached: [ItemID: CachedMedia]
        if let walked { cached = walked } else { cached = await cachedMediaEntries() }
        guard let player = handoffState.player, player.owns(completion) else { return }

        let queuedByID = Dictionary(uniqueKeysWithValues: logicalQueued.map { ($0.id, $0) })
        for id in suffixIDs where isFinishedHere(id) {
            journal?.note("auto-continue action=skip entry=\(id.rawValue) reason=finished-here")
        }
        // The snapshot only prunes candidates that are already gone; a file can still disappear
        // before a candidate's own start lookup, so everyone cached here stays in the walk.
        let candidates = suffixIDs.compactMap { id -> LibraryRow? in
            guard cached[backingEntryID(for: id)] != nil else { return nil }
            return queuedByID[id]
        }.filter {
            mediaState(for: $0.id) == .onPhone && !isFinishedHere($0.id)
                && LibraryListing.completionDate($0, finished: logicalFinished) == nil
        }
        for candidate in candidates {
            // Re-read after every await: a command given while the previous candidate was
            // looked at cancels the whole walk.
            guard let player = handoffState.player, player.owns(completion) else { return }
            journal?.note("auto-continue action=pick entry=\(candidate.id.rawValue) title=\"\(candidate.title.prefix(40))\"")
            let outcome = await startCached(candidate, kind: .automatic) { player in
                // The last look before the start itself: the candidate is still queued and
                // still unfinished, and nothing has been commanded since the end.
                player.owns(completion)
                    && self.automaticContinuationIsEligible(candidate.id)
            }
            switch outcome {
            case .started, .resumed:
                // Keep the live listener choice while advancing within the same show, unless
                // that show has an explicit policy. A new show's start already resolved its
                // own speed (or the phone default) in `startCached`; never copy the finished
                // show's rate over that destination decision.
                let source = rowAtFinish ?? endedRow
                if source?.kind == .podcastEpisode, candidate.kind == .podcastEpisode,
                   let endedShowID = source?.showID, candidate.showID == endedShowID,
                   showPlaybackSpeed(for: endedShowID) == nil {
                    player.setRate(completion.rate)
                }
                return
            case .superseded:
                // Withdrawal fences this candidate's delayed start without
                // revoking the natural completion's forward walk. A genuine
                // transport command still invalidates completion ownership.
                guard player.owns(completion) else { return }
                if !automaticContinuationIsEligible(candidate.id) { continue }
                return
            case .alreadyPlaying, .paused:
                return
            case .failed, .declined:
                break
            }
            // A command still cancels the walk. A decision can also make this candidate
            // ineligible during the start lookup; skip it even when its file remains cached.
            guard let player = handoffState.player, player.owns(completion) else { return }
            if !automaticContinuationIsEligible(candidate.id) { continue }

            let remainingCache = await cachedMediaEntries()
            // Recheck both playback intent and candidate eligibility after the cache await.
            guard let player = handoffState.player, player.owns(completion) else { return }
            if !automaticContinuationIsEligible(candidate.id) { continue }
            // A missing file is a stale cache snapshot; an eligible cached candidate that failed
            // to start for another reason remains the end of this attempt.
            guard remainingCache[backingEntryID(for: candidate.id)] == nil else { return }
        }
    }
    /// Prepared bytes alone do not authorize automatic continuation. Read
    /// current row/listening/removal state after every awaited admission step;
    /// explicit replay of a completed episode remains a separate user action.
    func automaticContinuationIsEligible(_ entryID: ItemID) -> Bool {
        let isCloudEpisode = isCloudSupplementalEntry(entryID)
        guard let row = logicalRow(for: entryID),
              (isCloudEpisode || decisionContent.entries[entryID]?.removal == LibraryRemoval.none),
              decisionContent.listening[entryID]?.isCompleted != true,
              mediaState(for: entryID) == .onPhone, !isFinishedHere(entryID) else { return false }
        return LibraryListing.completionDate(row, finished: logicalFinished) == nil
    }

}
