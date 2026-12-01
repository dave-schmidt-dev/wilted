import Foundation
import WiltedDomain

extension PlaybackController {
    /// Marks an audiobook volume or morning report finished from its Larder row, whether or not it
    /// is the item loaded here. The loaded item takes the normal `markCompleted()` path. Any other
    /// item gets a completed playback state for its ready revision, continuing its stored session,
    /// so it reads as played everywhere a played audiobook does. An item already completed is left
    /// alone.
    public func markStoredItemCompleted(_ target: ItemID) async throws {
        if itemID == target, currentRevision != nil {
            try await markCompleted()
            return
        }
        guard let stored = try await store.readyRevision(for: target) else {
            throw PlaybackControllerError.noLoadedRevision
        }
        let revision = stored.revision
        let persisted = try await store.playbackState(for: target, revisionID: revision.revisionID)
        if persisted?.completed == true { return }
        let state = try PlaybackState(
            itemID: target, revisionID: revision.revisionID,
            sessionID: persisted?.sessionID ?? Self.newSessionID(),
            sequence: max(1, (persisted?.sequence ?? 0) + 1),
            positionSeconds: revision.durationSeconds, durationSeconds: revision.durationSeconds,
            completed: true, intent: persisted?.intent ?? .progress, deviceID: deviceID,
            updatedAt: Timestamp(Date()))
        try await store.save(playback: state)
    }
}
