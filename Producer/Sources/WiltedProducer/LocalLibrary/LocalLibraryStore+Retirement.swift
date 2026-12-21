import Foundation
import SwiftData
import WiltedDomain

extension LocalLibraryStore {
    /// A new local choice follows the manual chronology this store has seen.
    public func freshLocalEpisodeDecisionTimestamp(_ ids: [ItemID], now: Date = Date()) throws -> Timestamp {
        try Timestamp(Self.freshLocalOwnerChoiceDate(ids, now: now, in: ModelContext(container)))
    }

    /// Deletes the revision, download, and artwork records naming the given
    /// episodes' media and returns the URLs they named. One fetch per record
    /// type; the caller commits with one save and only then hands the URLs to
    /// `deleteMediaIfUnreferenced`, so a failed save never deletes audio the
    /// surviving records still name. Dismissal calls it too; unsubscribe reads
    /// the same set through `mediaURLs`, because its staged cascade deletes
    /// these records in separate stages, so every removal reclaims the same
    /// set of files.
    static func deleteMediaRecords(
        forEpisodesWithIDs episodeIDs: Set<String>,
        in context: ModelContext
    ) throws -> [URL] {
        var doomedMedia: [URL] = []
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>())
        where episodeIDs.contains(record.itemID) {
            if let value = record.mediaURL, let mediaURL = URL(string: value) { doomedMedia.append(mediaURL) }
            context.delete(record)
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
        where episodeIDs.contains(record.episodeID) {
            if let value = record.localURL, let mediaURL = URL(string: value) { doomedMedia.append(mediaURL) }
            context.delete(record)
        }
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastArtworkRecord>())
        where episodeIDs.contains(record.ownerID) {
            if let value = record.localURL, let mediaURL = URL(string: value) { doomedMedia.append(mediaURL) }
            context.delete(record)
        }
        return doomedMedia
    }

    static func stageRetirementManualDecision(
        _ id: ItemID, at: Timestamp, lookup: EpisodeAssociationReadLookup, in context: ModelContext
    ) {
        if let record = lookup.decisions[id.rawValue] {
            record.decision = EpisodeDecision.skip.rawValue; record.source = EpisodeDecisionSource.manual.rawValue
            record.ruleID = nil; record.decidedAt = at.date
        } else {
            context.insert(LocalLibrarySchemaV16Models.EpisodeDecisionRecord(episodeID: id.rawValue,
                decision: EpisodeDecision.skip.rawValue, source: EpisodeDecisionSource.manual.rawValue,
                ruleID: nil, decidedAt: at.date))
        }
    }

    /// Returns the named Feed-retired episodes to the feed in `context`
    /// without saving. Legacy restoration preserves listening history and
    /// writes a fresh manual Keep in this same context.
    /// Only a retired row changes: a missing or dismissed one is unresolved
    /// (dismissal is the stronger removal and keeps its own restore pathway),
    /// and one with no removal is already at target. `episodeIDs` must be
    /// unique; each list keeps their order.
    @discardableResult
    static func stageUnretirement(
        _ episodeIDs: [ItemID], at: Date = Date(), includesDismissed: Bool = false,
        asOwnerChoice: Bool = true, recordAlreadyAtTargetOwnerChoice: Bool = false,
        in context: ModelContext
    ) throws -> (committed: [ItemID], alreadyAtTarget: [ItemID], unresolved: [ItemID], manualCommitted: [ItemID]) {
        let lookup = try EpisodeAssociationReadLookup(in: context)
        let byID = lookup.episodes
        let decisionByID = lookup.decisions
        let receipts = try context.fetch(FetchDescriptor<LocalLibrarySchemaV19Models.ManualCompletionReceiptRecord>())
        let now = at
        var committed: [ItemID] = []
        var manualCommitted: [ItemID] = []
        var unresolved: [ItemID] = []
        var alreadyAtTarget: [ItemID] = []
        var seen = Set<ItemID>()
        let expanded = episodeIDs.flatMap { lookup.state(for: $0)?.memberIDs ?? [$0] }
            .filter { seen.insert($0).inserted }
        var denied = Set<ItemID>()
        for id in episodeIDs where asOwnerChoice {
            let choice = EpisodeDecisionRecord(episodeID: id, decision: .keep, source: .manual, decidedAt: Timestamp(at))
            let applies = try shouldApplyEpisodeDecision(choice, in: context, lookup: lookup)
            try stageAssociationManualTie(choice, in: context, lookup: lookup)
            if !applies { denied.formUnion(lookup.state(for: id)?.memberIDs ?? [id]) }
        }
        for id in expanded {
            guard !denied.contains(id) else { unresolved.append(id); continue }
            if asOwnerChoice, let restored = try stageManualCompletionRestore(id, at: at, in: context,
                lookup: lookup, receiptCandidates: receipts) {
                if restored { committed.append(id); manualCommitted.append(id) } else { unresolved.append(id) }
                continue
            }
            guard let record = byID[id.rawValue] else { unresolved.append(id); continue }
            if record.removalKind == nil {
                alreadyAtTarget.append(id)
                if asOwnerChoice && recordAlreadyAtTargetOwnerChoice {
                    applyExplicitRestoreDecision(decisionByID[id.rawValue], for: id, at: now, in: context)
                    manualCommitted.append(id)
                }
                continue
            }
            let isAssociated = (lookup.state(for: id)?.memberIDs.count ?? 0) > 1
            guard includesDismissed || isAssociated || record.removalKind == PodcastEpisodeRemovalKind.retired.rawValue else { unresolved.append(id); continue }
            record.removalKind = nil; record.retiredAt = nil
            if asOwnerChoice {
                applyExplicitRestoreDecision(decisionByID[id.rawValue], for: id, at: now, in: context)
                manualCommitted.append(id)
            }
            committed.append(id)
        }
        return (committed, alreadyAtTarget, unresolved, manualCommitted)
    }

    /// Queues the named restored episodes for History's Restore: one row per
    /// logical episode, appended once, never current, so nothing starts
    /// playing. An episode still removed, or whose logical episode is already
    /// queued, is left alone, which makes a repeated Restore a no-op. Other
    /// restore paths (Feeds, phone intents, Undo) do not call this.
    @discardableResult
    public func requeueRestoredEpisodes(_ episodeIDs: [ItemID], at: Date = Date()) throws -> Bool {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }
        let lookup = try EpisodeAssociationReadLookup(in: context)
        let live = episodeIDs.filter { id in
            guard let record = lookup.episodes[id.rawValue] else { return false }
            return record.removalKind == nil
        }
        try Self.requeueRestoredEpisodes(live, at: at, lookup: lookup, in: context)
        guard context.hasChanges else { return false }
        try context.save()
        return true
    }

    /// Appends one queue row per restored logical episode, once. A receipt
    /// restore may already have put raw member placements back, in which case
    /// the logical episode is queued and nothing changes. Unassociated raw
    /// rows are never inferred from a shared feed.
    private static func requeueRestoredEpisodes(
        _ restoredIDs: [ItemID], at: Date, lookup: EpisodeAssociationReadLookup, in context: ModelContext
    ) throws {
        var seen = Set<ItemID>()
        let logicalIDs = restoredIDs.compactMap { id -> ItemID? in
            let representative = lookup.state(for: id)?.representativeID ?? id
            return seen.insert(representative).inserted ? representative : nil
        }
        guard !logicalIDs.isEmpty else { return }
        let queue = try context.fetch(FetchDescriptor<LocalLibrarySchemaV6Models.PodcastQueueRecord>())
        let queued = Set(queue.map(\.episodeID))
        var nextPosition = (queue.map { $0.position >= Self.podcastCurrentPositionOffset
            ? $0.position - Self.podcastCurrentPositionOffset : $0.position }.max() ?? -1) + 1
        for representative in logicalIDs {
            let members = lookup.state(for: representative)?.memberIDs ?? [representative]
            guard !members.contains(where: { queued.contains($0.rawValue) }) else { continue }
            context.insert(LocalLibrarySchemaV6Models.PodcastQueueRecord(
                try PodcastQueueEntry(episodeID: representative, position: nextPosition, addedAt: Timestamp(at))
            ))
            nextPosition += 1
        }
    }

    private static func applyExplicitRestoreDecision(
        _ existing: LocalLibrarySchemaV16Models.EpisodeDecisionRecord?, for episodeID: ItemID,
        at: Date, in context: ModelContext
    ) {
        if let existing {
            existing.decision = EpisodeDecision.keep.rawValue
            existing.source = EpisodeDecisionSource.manual.rawValue
            existing.ruleID = nil
            existing.decidedAt = at
        } else {
            context.insert(LocalLibrarySchemaV16Models.EpisodeDecisionRecord(episodeID: episodeID.rawValue,
                decision: EpisodeDecision.keep.rawValue, source: EpisodeDecisionSource.manual.rawValue,
                ruleID: nil, decidedAt: at))
        }
    }

    /// Store facts behind one History row's event timeline, limited to the
    /// current episode generation so a recreated row never inherits events
    /// recorded for an earlier episode with the same identifier.
    public struct HistoryTimelineFacts: Equatable, Sendable {
        /// The saved playback record on the ready revision, when one exists.
        public struct Playback: Equatable, Sendable {
            public let revisionID: RevisionID
            public let positionSeconds: Double
            public let durationSeconds: Double
            public let deviceID: String
            public let updatedAt: Timestamp
            public let completed: Bool

            public init(
                revisionID: RevisionID, positionSeconds: Double, durationSeconds: Double,
                deviceID: String, updatedAt: Timestamp, completed: Bool
            ) {
                self.revisionID = revisionID
                self.positionSeconds = positionSeconds
                self.durationSeconds = durationSeconds
                self.deviceID = deviceID
                self.updatedAt = updatedAt
                self.completed = completed
            }
        }

        public let episodeID: ItemID
        public let generationDate: Timestamp
        public let retiredAt: Timestamp?
        public let removalKind: PodcastEpisodeRemovalKind?
        public let completedAt: Timestamp?
        public let manualCompletionReceipts: [Timestamp]
        public let savedPlayback: Playback?

        public init(
            episodeID: ItemID, generationDate: Timestamp, retiredAt: Timestamp?,
            removalKind: PodcastEpisodeRemovalKind?, completedAt: Timestamp?,
            manualCompletionReceipts: [Timestamp], savedPlayback: Playback?
        ) {
            self.episodeID = episodeID
            self.generationDate = generationDate
            self.retiredAt = retiredAt
            self.removalKind = removalKind
            self.completedAt = completedAt
            self.manualCompletionReceipts = manualCompletionReceipts
            self.savedPlayback = savedPlayback
        }
    }

    /// Reads retirement, manual-finish receipts, completion and ready-revision
    /// playback facts for the named episodes. Every fact predating the
    /// episode's current generation date is omitted.
    public func historyTimelineFacts(
        for episodeIDs: [ItemID]
    ) throws -> [ItemID: HistoryTimelineFacts] {
        let rawIDs = Array(Set(episodeIDs.map(\.rawValue)))
        guard !rawIDs.isEmpty else { return [:] }
        let context = ModelContext(container)
        let episodes = try context.fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>(
            predicate: #Predicate { rawIDs.contains($0.id) }
        ))
        guard !episodes.isEmpty else { return [:] }
        let listening = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastListeningRecord>(
            predicate: #Predicate { rawIDs.contains($0.id) }
        ))
        let completedAtByID = Dictionary(
            listening.map { ($0.id, $0.completedAt) }, uniquingKeysWith: { first, _ in first }
        )
        let readyByItemID = try newestReadyRevisionsByItemID(in: context)
        let playbackByKey = try Self.historyPlaybackStates(for: rawIDs, in: context)
        let encodedIDs = try rawIDs.map { try JSONEncoder().encode($0) }
        let decoder = JSONDecoder()
        var receiptsByID: [String: Set<Date>] = [:]
        for receipt in try context.fetch(
            FetchDescriptor<LocalLibrarySchemaV19Models.ManualCompletionReceiptRecord>()
        ) {
            guard encodedIDs.contains(where: { receipt.members.range(of: $0) != nil }),
                  let members = try? decoder.decode([HistoryReceiptMember].self, from: receipt.members) else { continue }
            for member in members {
                guard let episode = episodes.first(where: { $0.id == member.episodeID }),
                      member.generation == episode.createdAt else { continue }
                receiptsByID[member.episodeID, default: []].insert(receipt.createdAt)
            }
        }
        var result: [ItemID: HistoryTimelineFacts] = [:]
        for record in episodes {
            guard let id = try? ItemID(rawValue: record.id) else { continue }
            let generationDate = Timestamp(record.createdAt)
            let retiredAt = record.retiredAt.map(Timestamp.init).flatMap {
                $0 >= generationDate ? $0 : nil
            }
            let completedAt = (completedAtByID[record.id] ?? nil).map(Timestamp.init).flatMap {
                $0 >= generationDate ? $0 : nil
            }
            let receipts = (receiptsByID[record.id] ?? [])
                .filter { $0 >= generationDate.date }.map(Timestamp.init).sorted()
            var savedPlayback: HistoryTimelineFacts.Playback?
            if let ready = readyByItemID[record.id],
               let state = playbackByKey["\(record.id)|\(ready.revisionID.rawValue)"],
               state.updatedAt >= generationDate {
                let duration = ready.revision.durationSeconds
                savedPlayback = HistoryTimelineFacts.Playback(
                    revisionID: ready.revisionID,
                    positionSeconds: min(max(state.positionSeconds, 0), duration),
                    durationSeconds: duration, deviceID: state.deviceID,
                    updatedAt: state.updatedAt, completed: state.completed
                )
            }
            result[id] = HistoryTimelineFacts(
                episodeID: id, generationDate: generationDate, retiredAt: retiredAt,
                removalKind: retiredAt == nil ? nil
                    : record.removalKind.flatMap(PodcastEpisodeRemovalKind.init(rawValue:)),
                completedAt: completedAt, manualCompletionReceipts: receipts,
                savedPlayback: savedPlayback
            )
        }
        return result
    }

    /// Valid saved playback states for the named items, keyed
    /// `"itemID|revisionID"` the way playback records and ready revisions are.
    static func historyPlaybackStates(
        for rawItemIDs: [String], in context: ModelContext
    ) throws -> [String: PlaybackState] {
        guard !rawItemIDs.isEmpty else { return [:] }
        let records = try context.fetch(FetchDescriptor<LocalLibrarySchemaV21Models.PlaybackRecord>(
            predicate: #Predicate { rawItemIDs.contains($0.itemID) }
        ))
        var states: [String: PlaybackState] = [:]
        for record in records {
            guard let itemID = try? ItemID(rawValue: record.itemID),
                  let revisionID = try? RevisionID(rawValue: record.revisionID),
                  let state = try? PlaybackState(
                      itemID: itemID, revisionID: revisionID, sessionID: record.sessionID,
                      sequence: record.sequence, positionSeconds: record.positionSeconds,
                      durationSeconds: record.durationSeconds, completed: record.completed,
                      intent: PlaybackIntent(rawValue: record.intent) ?? .progress,
                      deviceID: record.deviceID, updatedAt: Timestamp(record.updatedAt)
                  ) else { continue }
            states["\(record.itemID)|\(record.revisionID)"] = state
        }
        return states
    }
}

/// The completion-receipt fields History reads without decoding full rollback state.
private struct HistoryReceiptMember: Decodable {
    let episodeID: String
    let generation: Date
}
