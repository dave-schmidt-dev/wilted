import CloudKit
import Foundation

/// Counts the system's `CKAccountChanged` notifications for the life of one transport.
///
/// The transport reuses one confirmed account lookup between account events. An idle Mac runs no
/// engine fetch after its first one, and nothing shows `CKSyncEngine` reports an account change
/// while idle, so this count also marks the lookup stale. It is bumped in the notification
/// callback itself, so an owner check or a send that reads it afterwards sees the change at once.
/// Nothing here makes a request; the next owner check does, and holds on a mismatch.
final class CloudKitAccountChangeObservation: @unchecked Sendable {
    private let center: NotificationCenter
    private let lock = NSLock()
    private var changes: UInt64 = 0
    private var token: NSObjectProtocol?

    init(center: NotificationCenter) {
        self.center = center
        token = center.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { [weak self] _ in
            self?.bump()
        }
    }

    /// How many account-change notifications have arrived.
    var changeCount: UInt64 { lock.withLock { changes } }

    private func bump() { lock.withLock { changes &+= 1 } }

    deinit {
        if let token { center.removeObserver(token) }
    }
}
