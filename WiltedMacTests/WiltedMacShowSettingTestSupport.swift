import Foundation
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer
@testable import WiltedMac

/// Refuses the first `failures` intent-outcome publishes the way a per-record server failure does;
/// everything else passes through to the in-memory transport.
struct WiltedMacFlakyOutcomeTransport: LibraryTransport {
    let inner: InMemoryLibraryTransport
    let budget: Budget

    final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int
        private(set) var attempts = 0
        init(failures: Int) { remaining = failures }
        func attempt() -> Bool {
            lock.withLock {
                attempts += 1
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
        }
    }

    func operationGeneration() async -> UInt64 { await inner.operationGeneration() }
    func verifiedOwnerToken() async -> String? { await inner.verifiedOwnerToken() }
    func publishIntentOutcome(_ outcome: IntentOutcome) async throws {
        if budget.attempt() { throw LibraryTransportError.transport("injected per-record publish failure") }
        try await inner.publishIntentOutcome(outcome)
    }
    func intentOutcomes() async throws -> [IntentOutcome] { try await inner.intentOutcomes() }
    func fetchChanges(since token: LibraryChangeToken?) async throws -> LibraryChangeBatch {
        try await inner.fetchChanges(since: token)
    }
    func push(changes: [PendingLibraryChange]) async throws -> LibraryPushResult { try await inner.push(changes: changes) }
    func publishStats(_ stats: LibraryStats) async throws { try await inner.publishStats(stats) }
    func readStats() async throws -> LibraryStats? { try await inner.readStats() }
    func send(intent: LibraryIntent) async throws { try await inner.send(intent: intent) }
    func listIntents() async throws -> [LibraryIntent] { try await inner.listIntents() }
    func publish(_ record: DevicePlaybackPosition, as channel: PlaybackChannel) async throws {
        try await inner.publish(record, as: channel)
    }
    func fetchDeviceRecords() async throws -> LibraryDeviceRecords { try await inner.fetchDeviceRecords() }
    func poll(_ options: LibraryPollOptions) async throws -> LibraryPollResult { try await inner.poll(options) }
    func commitFetchedState(_ token: LibraryChangeToken?) async throws { try await inner.commitFetchedState(token) }
    func commitSentState(_ token: LibraryChangeToken?) async throws { try await inner.commitSentState(token) }
}

/// In-memory sync-state bytes that count writes and can run a hook right after each save.
actor WiltedMacShowSettingBytes {
    private var values: [String: Data] = [:]
    private(set) var writes = 0
    private var afterSave: (@Sendable () async -> Void)?

    func setAfterSave(_ hook: (@Sendable () async -> Void)?) { afterSave = hook }
    func value(for key: String) -> Data? { values[key] }
    func set(_ data: Data, for key: String) async {
        values[key] = data
        writes += 1
        await afterSave?()
    }
}

/// A stand-in for the model's live sync session: `restart()` keeps the owner and generation and
/// names a new session, the way a sync restart does while an old command is still running.
final class WiltedMacRestartableShowSettingSession: @unchecked Sendable {
    private final class Token {}
    private let lock = NSLock()
    private var token = Token()
    private let owner: String

    init(owner: String) { self.owner = owner }

    func restart() { lock.withLock { token = Token() } }

    /// A source bound to the session running now, as a handler created by that session gets in production.
    func boundSource() -> WiltedMacShowSettingCommandFence.Source {
        let binding = WiltedMacShowSettingCommandFence.SessionBinding()
        binding.bind(lock.withLock { token })
        return WiltedMacShowSettingCommandFence.bound(source, to: binding)
    }

    var source: WiltedMacShowSettingCommandFence.Source {
        { [self] in .init(owner: owner, generation: 1, identity: lock.withLock { ObjectIdentifier(token) }) }
    }
}
