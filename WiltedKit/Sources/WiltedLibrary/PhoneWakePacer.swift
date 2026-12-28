import Foundation

/// Paces the single record the Mac writes to wake the phone.
///
/// A fresh pacer starts with a wake pending, because a change written just before the last quit
/// may not have woken the phone. Every phone-visible change marks a wake pending, and a wake is
/// due once the pacer is pending and at least `SyncCadence.phoneWakeMinimumSpacing` has passed
/// since the last recorded wake.
public struct PhoneWakePacer: Equatable, Sendable {
    /// True while a change has not yet been followed by a sent wake.
    public private(set) var isPending: Bool
    /// When the last wake record was saved, or the last one read from the server.
    public private(set) var lastWakeAt: Date?

    /// Starts with a wake pending. `lastWakeAt` may seed the time of a wake read from the server.
    public init(lastWakeAt: Date? = nil) {
        isPending = true
        self.lastWakeAt = lastWakeAt
    }

    /// Notes a change the phone would fetch, making a wake pending again.
    public mutating func recordChange() {
        isPending = true
    }

    /// Whether a wake is due at `now`: pending, and at least the minimum spacing since the last wake.
    public func isDue(at now: Date) -> Bool {
        guard isPending else { return false }
        guard let lastWakeAt else { return true }
        return now.timeIntervalSince(lastWakeAt) >= SyncCadence.phoneWakeMinimumSpacing
    }

    /// Records that a wake record was saved at `date`, clearing the pending wake.
    public mutating func recordWakeSent(at date: Date) {
        isPending = false
        lastWakeAt = date
    }

    /// Learns the send time of a wake record already on the server without clearing the pending wake.
    /// A fresh launch uses this so a recent wake from an earlier launch still spaces the next one.
    public mutating func learnLastWake(at date: Date) {
        lastWakeAt = date
    }
}
