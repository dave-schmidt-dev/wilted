import Foundation
import SwiftData
import WiltedDomain

/// What a guarded audiobook queue removal did.
public enum AudiobookQueueRemoval: Equatable, Sendable {
    /// The entry was in the durable queue and this save took it out.
    case removed
    /// The entry was not queued, so there was nothing to remove (a replay after the removal landed).
    case alreadyAbsent
    /// An owner choice newer than the decision's own dated choice stands, so the queue was not touched.
    case superseded
}

extension LocalLibraryStore {
    private typealias AudiobookQueueRecord = LocalLibrarySchemaV6Models.PodcastQueueRecord

    /// Takes a stored audiobook off the durable queue in one save, but only while no owner choice
    /// newer than `value` (the decision's dated choice) stands.
    ///
    /// The guard and the removal share one transaction, so a newer Keep that commits first can never
    /// be undone by an older Remove: the removal sees it and answers `.superseded`. The other
    /// entries keep their order and the current episode keeps its mark, unless it is the one removed.
    public func removeQueuedAudiobook(
        _ id: ItemID, unlessSupersededBy value: EpisodeDecisionRecord
    ) throws -> AudiobookQueueRemoval {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }
        guard try Self.shouldApplyEpisodeDecision(value, in: context) else { return .superseded }
        let records = try context.fetch(FetchDescriptor<AudiobookQueueRecord>())
            .sorted { lhs, rhs in
                let (left, right) = (Self.audiobookQueueDecodedPosition(lhs.position), Self.audiobookQueueDecodedPosition(rhs.position))
                return left != right ? left < right : lhs.episodeID < rhs.episodeID
            }
        guard let removed = records.first(where: { $0.episodeID == id.rawValue }) else { return .alreadyAbsent }
        context.delete(removed)
        let remaining = records.filter { $0.episodeID != id.rawValue }
        for (position, record) in remaining.enumerated() {
            let stored = position + (record.position >= Self.podcastCurrentPositionOffset ? Self.podcastCurrentPositionOffset : 0)
            if record.position != stored { record.position = stored }
        }
        try context.save()
        return .removed
    }

    private static func audiobookQueueDecodedPosition(_ position: Int) -> Int {
        position >= podcastCurrentPositionOffset ? position - podcastCurrentPositionOffset : position
    }
}
