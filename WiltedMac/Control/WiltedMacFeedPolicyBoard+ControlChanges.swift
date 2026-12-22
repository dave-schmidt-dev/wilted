import Foundation
import Observation

extension WiltedMacFeedPolicyBoard {
    /// Reloads this board whenever a control command changes a setting it shows.
    ///
    /// A board keeps its own copy of each feed's policy and builds its next write from that copy.
    /// Left stale after a command, it would show the old value and write it back with the next edit.
    ///
    /// Started by the first load, not by `init`: SwiftUI builds and drops a board on every pass
    /// over a view that owns one, and each would leave an observer behind on the model.
    func startObservingControlChanges() {
        guard observesControlChanges, !isObservingControlChanges else { return }
        isObservingControlChanges = true
        observeControlChanges()
    }

    private func observeControlChanges() {
        withObservationTracking {
            _ = model.controlSettingsRevision
        } onChange: { [weak self] in
            // Runs inside the model's willSet, which is always on the main actor.
            MainActor.assumeIsolated { self?.controlSettingsDidChange() }
        }
    }

    private func controlSettingsDidChange() {
        controlReloadTask = Task { @MainActor [weak self] in
            // Armed again once the new revision is in place, so one change fires once.
            self?.observeControlChanges()
            await self?.reload()
        }
    }
}
