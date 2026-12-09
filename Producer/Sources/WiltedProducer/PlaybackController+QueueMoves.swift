import Foundation
import WiltedDomain

extension PlaybackController {
    /// Moves currently queued members of `moving` relative to `anchors` in one durable store save.
    public func movePodcastQueueEntries(
        _ moving: [ItemID],
        afterAny anchors: [ItemID]?,
        receiptMarker: DecisionReorderMarker? = nil
    ) async throws -> PodcastQueueMoveResult {
        try await store.movePodcastQueueEntries(moving, afterAny: anchors, receiptMarker: receiptMarker)
    }

    /// Replaces the durable podcast queue order when it still matches `expected`.
    public func replacePodcastQueueOrder(
        expected: [ItemID],
        ordered: [ItemID]
    ) async throws -> PodcastQueueMoveResult {
        try await store.replacePodcastQueueOrder(expected: expected, ordered: ordered)
    }
}
