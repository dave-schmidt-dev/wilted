import Foundation

#if canImport(WiltedProducer)
import WiltedDomain
import WiltedLibrary
import WiltedProducer
#endif

extension WiltedMacModel {
#if canImport(WiltedProducer)
    enum FeedDecision: Equatable { case keep, skip, restore, undoSkip(SoftSkipRecord) }

    /// Captures the visible order before the task starts. The task is entered
    /// in the same finite-writer ledger that model close already drains.
    func decideFeedEpisodes(_ decision: FeedDecision, episodes candidates: [WiltedMacEpisode], at: Timestamp? = nil, offerUndo: Bool = false) {
        let captured = uniqueFeedDecisionEpisodes(candidates)
        let ids = captured.map(\.id)
        guard !ids.isEmpty, pendingFeedDecisionIDs.isDisjoint(with: ids), !isClosingTemporaryState else { return }
        // A Skip that offers Undo withdraws the waiting preparation only once its window closes.
        if decision == .skip, !offerUndo {
            for id in ids { withdrawPreparationRequest(for: id) }
        }
        if decision == .keep || decision == .skip {
            let refs = captured.map(WiltedMacNavigationState.Receipt.init)
            for ref in refs { queueUI.attempts[ref] = decision == .keep }
            if decision == .keep { queueUI.saving.insert(contentsOf: refs, at: 0) }
        }
        pendingFeedDecisionIDs.formUnion(ids)
        failedFeedDecisionIDs.subtract(ids)
        let token = UUID()
        let predecessor = feedDecisionWriteTailToken.flatMap { subscriptionWriteTasks[$0] }
        let task = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.subscriptionWriteTasks[token] = nil
                    if self.feedDecisionWriteTailToken == token { self.feedDecisionWriteTailToken = nil }
                }
            }
            guard let self else { return }
            // Captured before registration, so disjoint Feed decisions commit
            // in admission order and an older post-commit hook cannot publish
            // its queue snapshot after a newer durable writer.
            if let predecessor { await predecessor.value }
            guard !self.isClosingTemporaryState, !Task.isCancelled else {
                self.settleFeedDecision(captured.map(\.id), committed: [])
                return
            }
            await self.commitFeedDecision(decision, captured: captured, at: at, offerUndo: offerUndo)
        }
        // This synchronous insertion precedes the task body's first await.
        subscriptionWriteTasks[token] = task
        feedDecisionWriteTailToken = token
    }

    private func uniqueFeedDecisionEpisodes(_ candidates: [WiltedMacEpisode]) -> [WiltedMacEpisode] {
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.id).inserted }
    }

    private func commitFeedDecision(_ decision: FeedDecision, captured: [WiltedMacEpisode], at: Timestamp?, offerUndo: Bool) async {
        guard let store else { settleFeedDecision(captured.map(\.id), committed: []); return }
        let ids = captured.compactMap { try? ItemID(rawValue: $0.id) }
        guard ids.count == captured.count else { settleFeedDecision(captured.map(\.id), committed: []); return }
        do {
            await fixturePodcastInstallTask?.value
            guard !isClosingTemporaryState, !Task.isCancelled else {
                settleFeedDecision(captured.map(\.id), committed: [])
                return
            }
            try await feedDecisionBeforeCommitForTesting?()
            guard !isClosingTemporaryState, !Task.isCancelled else {
                settleFeedDecision(captured.map(\.id), committed: [])
                return
            }
            let originatedAt: Timestamp
            if let at { originatedAt = at }
            else { originatedAt = try await store.freshLocalEpisodeDecisionTimestamp(ids, now: manualCompletionNow()) }
            switch decision {
            case .keep:
                let outcome = try await commitManualKeep(captured, store: store, at: originatedAt)
                let (changed, accepted) = (outcome.changed, outcome.accepted)
                if !accepted.isEmpty {
                    advanceLibraryReadProvenance()
                    podcastQueueRefreshGeneration &+= 1
                }
                await feedDecisionAfterDurableCommitForTesting?()
                guard !isClosingTemporaryState, !Task.isCancelled else { return }
                podcastQueueIDs = outcome.queueIDs
                settleFeedDecision(captured.map(\.id), committed: accepted)
                for episode in outcome.downloads { downloadEpisode(episode, automatic: true) }
                podcastOperationMessage = decisionMessage("Kept", changed: changed.count, accepted: accepted.count, unresolved: outcome.unresolved.count)
            case .skip:
                let retiredAt = originatedAt
                // Written before the retirement commits, so a quit or a cancel between the commit and the
                // offer cannot leave the audio kept with nothing to clear it at the next launch.
                let intent = offerUndo ? recordSoftSkipIntent(ids: ids, at: retiredAt) : nil
                let result: PodcastEpisodeBatchResult
                do {
                    result = try await store.retireEpisodes(
                        ids, at: retiredAt, asOwnerChoice: true, deferringMediaDeletion: offerUndo)
                } catch {
                    if let intent { replacePending(intent, with: nil) }
                    throw error
                }
                for id in result.committed { notePlaybackJournal(.remove, itemID: id) }
                let changed = Set(result.committed.map(\.rawValue))
                let accepted = changed.union(result.alreadyAtTarget.map(\.rawValue))
                // The originating owner choice committed atomically with group retirement.
                if !accepted.isEmpty { advanceLibraryReadProvenance() }
                await feedDecisionAfterDurableCommitForTesting?()
                guard !isClosingTemporaryState, !Task.isCancelled else { return }
                var retirementTimes = result.retiredAtByID.mapValues(\.date)
                for id in result.committed { retirementTimes[id] = retiredAt.date }
                applyRetirement(to: accepted, at: retirementTimes)
                settleFeedDecision(captured.map(\.id), committed: accepted)
                podcastOperationMessage = decisionMessage("Skipped", changed: changed.count, accepted: accepted.count, unresolved: result.unresolved.count)
                let feedIDs = Set(captured.filter { changed.contains($0.id) }.compactMap(\.feedID))
                if offerUndo, !changed.isEmpty {
                    // Undo covers every episode this Skip retired, linked ones included, and puts each
                    // back exactly as it was; a member someone has acted on since is left alone.
                    if result.unresolved.isEmpty { podcastOperationMessage = nil }
                    offerSoftSkipUndo(
                        SoftSkipRecord(retiredAt: retiredAt, committed: result.committed,
                                       alreadyAtTarget: result.alreadyAtTarget, prior: result.priorDecisions),
                        rows: captured, changed: changed.count, replacing: intent
                    )
                } else if !changed.isEmpty {
                    // A retirement frees a kept slot: let the feed's oldest waiting episode in.
                    await releaseWaitingEpisodes(feedIDs: feedIDs)
                }
                // Nothing was retired, so no cleanup is owed.
                if let intent, changed.isEmpty { replacePending(intent, with: nil) }
            case let .undoSkip(record):
                let restored = try await commitUndoSoftSkip(record, rows: captured, store: store)
                guard !isClosingTemporaryState, !Task.isCancelled else { return }
                settleFeedDecision(captured.map(\.id), committed: restored)
                podcastOperationMessage = restored.isEmpty
                    ? "Nothing to undo: those episodes changed since."
                    : "Restored \(restored.count) episode\(restored.count == 1 ? "" : "s")."
                // Google may have handed one back during the Undo time.
                if !restored.isEmpty { await resumeKeptRouteDownloads() }
            case .restore:
                let result = try await store.restoreEpisodes(ids, at: at?.date)
                for id in result.committed {
                    notePlaybackJournal(.restore, itemID: id)
                }
                let changed = Set(result.committed.map(\.rawValue))
                let accepted = changed.union(result.alreadyAtTarget.map(\.rawValue))
                // Receipt Restore committed fresh Keep atomically; do not
                // rewrite it afterwards or turn a conflicting member into Keep.
                let remaining = changed.subtracting(result.atomicOwnerDecisionIDs.map(\.rawValue))
                try await recordManualDecisions(.keep, for: remaining, at: originatedAt, store: store)
                if !accepted.isEmpty {
                    advanceLibraryReadProvenance()
                    podcastQueueRefreshGeneration &+= 1
                }
                await feedDecisionAfterDurableCommitForTesting?()
                guard !isClosingTemporaryState, !Task.isCancelled else { return }
                await refreshPodcastQueueState()
                guard !isClosingTemporaryState, !Task.isCancelled else { return }
                await reloadLibraryRows()
                guard !isClosingTemporaryState, !Task.isCancelled else { return }
                settleFeedDecision(captured.map(\.id), committed: accepted)
                podcastOperationMessage = decisionMessage("Restored", changed: changed.count, accepted: accepted.count, unresolved: result.unresolved.count)
            }
        } catch {
            settleFeedDecision(captured.map(\.id), committed: [])
            podcastOperationMessage = "Feed decision could not be saved."
        }
    }

    private func settleFeedDecision(_ ids: [String], committed: Set<String>) {
        let settled = Set(ids)
        let kept = queueUI.saving.filter { committed.contains($0.episodeID) && settled.contains($0.episodeID) }
        queueUI.saving.removeAll { settled.contains($0.episodeID) }
        queueUI.attempts = queueUI.attempts.filter { !committed.contains($0.key.episodeID) }
        if !kept.isEmpty {
            let inserted = Set(kept)
            navigationState.kept = kept + navigationState.kept.filter { !inserted.contains($0) }
        }
        navigationState.selectedFeedEpisodeIDs.subtract(committed)
        pendingFeedDecisionIDs.subtract(ids)
        failedFeedDecisionIDs.subtract(committed)
        failedFeedDecisionIDs.formUnion(ids.filter { !committed.contains($0) })
    }

    func advanceLibraryReadProvenance() {
        libraryReadEpoch &+= 1
        lastAppliedLibraryReadEpoch = libraryReadEpoch
    }

    private func decisionMessage(_ verb: String, changed: Int, accepted: Int, unresolved: Int) -> String {
        guard unresolved > 0 else {
            return changed == 0 ? "Those episodes were already \(verb.lowercased())." : "\(verb) \(changed) episode\(changed == 1 ? "" : "s")."
        }
        return "\(verb) \(accepted) of \(accepted + unresolved); \(unresolved) remain selected to retry."
    }

    private func applyRetirement(to ids: Set<String>, at retiredAtByID: [ItemID: Date]) {
        episodes = episodes.map { episode in
            guard ids.contains(episode.id), let id = try? ItemID(rawValue: episode.id) else { return episode }
            var value = episode
            value.retiredAt = retiredAtByID[id] ?? value.retiredAt
            value.removalKind = .retired
            return value
        }
    }


#endif
}
