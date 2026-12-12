import Foundation
import WiltedDomain
import WiltedLibrary

enum LibraryPendingPlaybackReplay {
    static func storedPosition(
        entryID: ItemID, pending: (position: Double, savedAt: Date),
        observed: ObservedPlayback?, deviceID: String, currentRevision: RevisionID
    ) -> HandoffCoordinator.StoredPosition? {
        guard let record = observed?.record, record.deviceID == deviceID, record.entryID == entryID,
              !record.isPlaying, record.revision == currentRevision,
              abs(record.positionSeconds - max(0, pending.position)) < 0.01 else { return nil }
        return HandoffCoordinator.StoredPosition(
            entryID: entryID, revision: record.revision, positionSeconds: record.positionSeconds,
            updatedAt: pending.savedAt)
    }

    static func isResolved(_ position: DevicePlaybackPosition, by records: LibraryDeviceRecords) -> Bool {
        records.progress.contains { observed in
            observed.record.deviceID == position.deviceID && observed.record.entryID == position.entryID
                && observed.record.revision == position.revision && !observed.record.isPlaying
                && abs(observed.record.positionSeconds - position.positionSeconds) < 0.5
        }
    }

    static func isExactCloudCheckpoint(_ checkpoint: CloudPlaybackProgress,
                                      scope: PreparationAuthorityScope,
                                      position: DevicePlaybackPosition) -> Bool {
        checkpoint.scope == scope && checkpoint.position == position
    }
}

extension LibraryAppModel {
    /// Keeps the paused exact-revision checkpoint with the listener's scoped cloud handback.
    /// The existing HandoffCoordinator still publishes the same DevicePlaybackPosition to the Mac.
    func persistCloudPlaybackCheckpoint(
        _ position: DevicePlaybackPosition, whileCurrent: @MainActor () -> Bool = { true }
    ) async {
        guard whileCurrent(), !position.isPlaying, cloudCatalogIsCurrent,
              !decisionContent.queue.contains(where: { $0.entryID == position.entryID }),
              let item = cloudState.managedItem(position.entryID), item.state == .ready,
              !item.isTombstone, item.revisionID == position.revision,
              let delivery = cloudState.delivery, let binding = cloudState.ownerBinding,
              let context = await cloudHostContext(), context.ownerToken == binding.libraryOwnerToken else { return }
        guard whileCurrent(), await cloudHostContextIsCurrent(context),
              cloudState.managedItem(position.entryID)?.revisionID == position.revision else { return }
        do {
            let checkpoint = try await delivery.storePlaybackProgress(position)
            guard checkpoint.scope == binding.scope else { return }
            guard whileCurrent(), await cloudHostContextIsCurrent(context),
                  cloudState.managedItem(position.entryID)?.revisionID == position.revision else {
                return
            }
        } catch {
            // The local own-position store and HandoffCoordinator remain the playback source of truth.
        }
    }
}
