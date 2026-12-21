import Foundation

/// The Cloud spend-note writes that are still running. Each note records which
/// execution a run belongs to, so the next launch can cancel it. Quit awaits
/// this set (within its settle budget) instead of leaving the writes to a
/// detached task the process may exit under.
final class WiltedCloudNoteWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: Task<Void, Never>] = [:]

    /// How many writes have started and not finished.
    var pendingCount: Int { lock.withLock { pending.count } }

    /// Starts `operation` off the main actor and tracks it until it finishes.
    func start(_ operation: @escaping @Sendable () async -> Void) {
        let id = UUID()
        // Held across the insert, so a write that finishes at once still finds its entry.
        lock.lock()
        defer { lock.unlock() }
        pending[id] = Task.detached(priority: .utility) { [self] in
            await operation()
            lock.withLock { _ = pending.removeValue(forKey: id) }
        }
    }

    /// Returns when every started write has finished or `deadline` passes.
    func settle(until deadline: ContinuousClock.Instant) async {
        while pendingCount > 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
