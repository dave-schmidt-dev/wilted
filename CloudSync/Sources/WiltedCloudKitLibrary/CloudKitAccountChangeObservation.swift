import CloudKit
import Foundation

/// Listens for the system's `CKAccountChanged` notification for the life of one transport.
///
/// The transport reuses one confirmed account lookup between account events. An idle Mac runs no
/// engine fetch after its first one, and nothing shows `CKSyncEngine` reports an account change
/// while idle, so the system notification also marks the lookup stale. The handler only
/// invalidates; the next owner check makes the one CloudKit request and holds on a mismatch.
final class CloudKitAccountChangeObservation: @unchecked Sendable {
    private let center: NotificationCenter
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var token: NSObjectProtocol?

    init(center: NotificationCenter) {
        self.center = center
        token = center.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { [weak self] _ in
            self?.fire()
        }
    }

    /// Set once the transport can receive calls; a notification before then has nothing to invalidate.
    func setHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { self.handler = handler }
    }

    private func fire() {
        lock.withLock { handler }?()
    }

    deinit {
        if let token { center.removeObserver(token) }
    }
}
