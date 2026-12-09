import Foundation
import SwiftData
import WiltedDomain

/// Why an ID-relative podcast queue move or order replacement did not apply.
public enum PodcastQueueMoveRefusal: Equatable, Sendable {
    /// None of the requested mover IDs is currently in the durable queue.
    case notQueued
    /// `anchors` was provided, and none of its IDs is currently in the durable queue.
    case anchorNotQueued
    /// At least one anchor ID is also a mover ID.
    case anchorIsMover
    /// A mover is the queue's durable `currentEpisodeID`.
    case currentEpisode
    /// Durable queue membership or order changed since the caller's `expected` snapshot.
    case stale
}

/// Outcome of a durable podcast queue move or expected-order replacement.
public enum PodcastQueueMoveResult: Equatable, Sendable {
    /// The durable queue order changed and was committed in one save.
    case moved([ItemID])
    /// The requested placement already matches the durable queue order; nothing was written.
    case unchanged
    /// The operation was refused without modifying durable state.
    case notApplicable(PodcastQueueMoveRefusal)
}

extension LocalLibraryStore {
    private typealias QueueMoveRecord = LocalLibrarySchemaV6Models.PodcastQueueRecord

    /// Moves all currently queued members of `moving` after the last currently queued member
    /// of `anchors` (or to the head of the queue when `anchors` is `nil`) in one durable save.
    ///
    /// Movers keep their existing durable relative order, every non-moving entry keeps its
    /// durable relative position, and `currentEpisodeID` is never changed.
    ///
    /// With `receiptMarker`, a `.moved` or `.unchanged` answer also marks the phone reorder's begun
    /// receipt as moved in the same save, so a replayed reorder never moves again. A refusal marks
    /// nothing.
    public func movePodcastQueueEntries(
        _ moving: [ItemID],
        afterAny anchors: [ItemID]?,
        receiptMarker: DecisionReorderMarker? = nil
    ) throws -> PodcastQueueMoveResult {
        try stagePodcastQueueEntriesMove(moving, afterAny: anchors, receiptMarker: receiptMarker)
    }

    /// Replaces the durable queue order in one save when the durable queue still matches
    /// `expected`. `ordered` must be a permutation of unique `expected` IDs; `currentEpisodeID`
    /// is preserved and never overwritten.
    public func replacePodcastQueueOrder(
        expected: [ItemID],
        ordered: [ItemID]
    ) throws -> PodcastQueueMoveResult {
        try stagePodcastQueueOrderReplacement(expected: expected, ordered: ordered)
    }

    func stagePodcastQueueEntriesMove(
        _ moving: [ItemID],
        afterAny anchors: [ItemID]?,
        receiptMarker: DecisionReorderMarker? = nil,
        contextFactory: (@Sendable () throws -> ModelContext)? = nil
    ) throws -> PodcastQueueMoveResult {
        let context = try contextFactory?() ?? ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }

        let snapshot = try Self.fetchDurableQueueSnapshot(in: context)
        let movingSet = Set(moving)
        let queuedMovers = snapshot.order.filter { movingSet.contains($0) }
        guard !queuedMovers.isEmpty else {
            return .notApplicable(.notQueued)
        }
        if let currentEpisodeID = snapshot.currentEpisodeID, movingSet.contains(currentEpisodeID) {
            return .notApplicable(.currentEpisode)
        }

        var reordered = snapshot.order.filter { !movingSet.contains($0) }
        let insertionIndex: Int
        if let anchors {
            let anchorSet = Set(anchors)
            guard anchorSet.isDisjoint(with: movingSet) else {
                return .notApplicable(.anchorIsMover)
            }
            guard let lastAnchorIndex = reordered.lastIndex(where: { anchorSet.contains($0) }) else {
                return .notApplicable(.anchorNotQueued)
            }
            insertionIndex = lastAnchorIndex + 1
        } else {
            insertionIndex = 0
        }

        reordered.insert(contentsOf: queuedMovers, at: insertionIndex)
        guard reordered != snapshot.order else {
            // The placement already holds; the step is still done, so the replay must not move again.
            if let receiptMarker {
                try Self.stageDecisionReorderMarker(receiptMarker, in: context)
                if context.hasChanges { try context.save() }
            }
            return .unchanged
        }

        Self.applyQueueOrder(
            reordered,
            recordsByID: snapshot.recordsByID,
            currentEpisodeID: snapshot.currentEpisodeID
        )
        if let receiptMarker {
            try Self.stageDecisionReorderMarker(receiptMarker, in: context)
        }
        try context.save()
        return .moved(reordered)
    }

    func stagePodcastQueueOrderReplacement(
        expected: [ItemID],
        ordered: [ItemID],
        contextFactory: (@Sendable () throws -> ModelContext)? = nil
    ) throws -> PodcastQueueMoveResult {
        guard Set(expected).count == expected.count,
              ordered.count == expected.count,
              Set(ordered).count == ordered.count,
              Set(ordered) == Set(expected) else {
            throw LocalLibraryStoreError.invalidPodcastState("podcast queue order must be a permutation")
        }

        let context = try contextFactory?() ?? ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }

        let snapshot = try Self.fetchDurableQueueSnapshot(in: context)
        guard snapshot.order == expected else {
            return .notApplicable(.stale)
        }
        guard ordered != snapshot.order else {
            return .unchanged
        }

        Self.applyQueueOrder(
            ordered,
            recordsByID: snapshot.recordsByID,
            currentEpisodeID: snapshot.currentEpisodeID
        )
        try context.save()
        return .moved(ordered)
    }

    private struct DurableQueueSnapshot {
        let recordsByID: [ItemID: QueueMoveRecord]
        let order: [ItemID]
        let currentEpisodeID: ItemID?
    }

    private static func fetchDurableQueueSnapshot(in context: ModelContext) throws -> DurableQueueSnapshot {
        let records = try context.fetch(FetchDescriptor<QueueMoveRecord>())
            .sorted(by: queueMoveRecordPrecedes)
        var recordsByID: [ItemID: QueueMoveRecord] = [:]
        recordsByID.reserveCapacity(records.count)
        var order: [ItemID] = []
        order.reserveCapacity(records.count)
        var currentEpisodeID: ItemID?
        for record in records {
            guard let id = try? ItemID(rawValue: record.episodeID) else { continue }
            recordsByID[id] = record
            order.append(id)
            if currentEpisodeID == nil, record.position >= podcastCurrentPositionOffset {
                currentEpisodeID = id
            }
        }
        return DurableQueueSnapshot(
            recordsByID: recordsByID,
            order: order,
            currentEpisodeID: currentEpisodeID
        )
    }

    private static func applyQueueOrder(
        _ ordered: [ItemID],
        recordsByID: [ItemID: QueueMoveRecord],
        currentEpisodeID: ItemID?
    ) {
        for (position, id) in ordered.enumerated() {
            guard let record = recordsByID[id] else { continue }
            let storedPosition = position + (id == currentEpisodeID ? podcastCurrentPositionOffset : 0)
            if record.position != storedPosition {
                record.position = storedPosition
            }
        }
    }

    private static func decodedQueueMovePosition(_ position: Int) -> Int {
        position >= podcastCurrentPositionOffset ? position - podcastCurrentPositionOffset : position
    }

    private static func queueMoveRecordPrecedes(_ lhs: QueueMoveRecord, _ rhs: QueueMoveRecord) -> Bool {
        let lhsPosition = decodedQueueMovePosition(lhs.position)
        let rhsPosition = decodedQueueMovePosition(rhs.position)
        if lhsPosition != rhsPosition { return lhsPosition < rhsPosition }
        return lhs.episodeID < rhs.episodeID
    }
}
