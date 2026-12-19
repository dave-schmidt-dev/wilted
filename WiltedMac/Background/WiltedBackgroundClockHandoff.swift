import Dispatch
import Foundation

/// Waits once off-main on the exact owner lock that blocked an alarm.
/// The file lock is dropped before its caller retries normal ownership.
@MainActor
final class WiltedBackgroundClockHandoff {
    private struct Waiter {
        let id: UUID
        let lockName: String
        var continuations: [CheckedContinuation<Bool, Never>]
    }

    private let directory: URL
    private var waiter: Waiter?
    private var generation: UInt64 = 0
    private var parkedOpening: WiltedScheduleClock.Event?
    private var parkedReport: WiltedScheduleClock.Event?
    private var isWaiting = false

    init(directory: URL) {
        self.directory = directory
    }

    /// Keep only the latest alarm of each kind while the app owns the
    /// library. Both locks must be free to run either kind, so a single
    /// release is enough to retry normal ownership and revalidate the dates.
    func enqueue(
        _ event: WiltedScheduleClock.Event,
        blockedBy lockName: String,
        resume: @escaping @MainActor (WiltedScheduleClock.Event) async -> Void
    ) {
        switch event {
        case .offPeak: parkedOpening = event
        case .report: parkedReport = event
        // The readiness check never needs the library, so it is never blocked.
        case .preWindow: return
        }
        guard !isWaiting else { return }
        isWaiting = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let released = await waitForRelease(of: lockName)
            let pending = [parkedOpening, parkedReport].compactMap { $0 }
            parkedOpening = nil
            parkedReport = nil
            isWaiting = false
            guard released else {
                if !pending.isEmpty { WiltedBackgroundWarning.write(.stateUnavailable, in: directory) }
                return
            }
            for alarm in pending { await resume(alarm) }
        }
    }

    /// Waits for the named advisory lock to become acquirable. No owner lock
    /// remains held when this method returns.
    func waitForRelease(of lockName: String) async -> Bool {
        if var existing = waiter {
            guard existing.lockName == lockName else { return false }
            return await withCheckedContinuation { continuation in
                existing.continuations.append(continuation)
                waiter = existing
            }
        }

        generation &+= 1
        let id = UUID()
        let scheduledGeneration = generation
        let directory = self.directory
        return await withCheckedContinuation { continuation in
            waiter = Waiter(id: id, lockName: lockName, continuations: [continuation])
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let acquired: Bool
                do {
                    switch try WiltedBackgroundFileLock.acquire(
                        directory: directory, name: lockName, nonblocking: false
                    ) {
                    case let .acquired(lock):
                        lock.release()
                        acquired = true
                    case .busy:
                        acquired = false
                    }
                } catch {
                    acquired = false
                }
                Task { @MainActor [weak self] in
                    self?.complete(id: id, generation: scheduledGeneration, acquired: acquired)
                }
            }
        }
    }

    /// Invalidates any waiter result without abandoning the blocking file
    /// operation. Its descriptor is always released before completion.
    func invalidate() {
        generation &+= 1
        parkedOpening = nil
        parkedReport = nil
    }

    private func complete(id: UUID, generation scheduledGeneration: UInt64, acquired: Bool) {
        guard let current = waiter, current.id == id else { return }
        waiter = nil
        let accepted = generation == scheduledGeneration && acquired
        for continuation in current.continuations { continuation.resume(returning: accepted) }
    }
}
