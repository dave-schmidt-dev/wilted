import Foundation
import os
import WiltedLibrary

/// Binds one show-setting write (a phone command or a Mac-local edit) to the owner and sync
/// session it started under. `check()` reads both live from the source at every call, never from
/// a captured transport, so an account change or a sync restart makes the write throw
/// `LibraryTransportError.superseded` before it can touch the store or publish an outcome.
struct WiltedMacShowSettingCommandFence: Sendable {
    /// What a source reports about the sync session right now.
    struct Session: Equatable, Sendable {
        var owner: String?
        var generation: UInt64
        /// Names the running sync session, so a restart that reuses a generation number still differs.
        var identity: ObjectIdentifier?
        /// True when the source already knows this reading belongs to a session that is gone:
        /// a restart or owner change happened while it was being read, or the reader was created
        /// by an earlier session. Capture and every check throw `superseded`.
        var isSuperseded = false
    }

    /// Ties a handler's session source to the sync session that created it, so a handler that
    /// starts running after a restart cannot adopt the new session as its own.
    final class SessionBinding: @unchecked Sendable {
        private let lock = NSLock()
        private weak var anchor: AnyObject?
        private var isBound = false

        init() {}

        /// Binds to `anchor` (the sync controller). Held weakly, so a released session never matches
        /// a later object that reuses its address.
        func bind(_ anchor: AnyObject) {
            lock.withLock { self.anchor = anchor; isBound = true }
        }

        /// True while unbound (the session is still being built) or while `identity` names the bound session.
        func matches(_ identity: ObjectIdentifier?) -> Bool {
            lock.withLock {
                guard isBound else { return true }
                guard let anchor else { return false }
                return identity == ObjectIdentifier(anchor)
            }
        }
    }

    /// Wraps `source` so every reading from a session other than the bound one is marked superseded.
    static func bound(_ source: @escaping Source, to binding: SessionBinding) -> Source {
        {
            var session = await source()
            if !binding.matches(session.identity) { session.isSuperseded = true }
            return session
        }
    }

    typealias Source = @Sendable () async -> Session

    let owner: String
    private let generation: UInt64
    private let identity: ObjectIdentifier?
    private let source: Source

    private init(owner: String, session: Session, source: @escaping Source) {
        self.owner = owner
        generation = session.generation
        identity = session.identity
        self.source = source
    }

    /// Captures the current session; throws `notApproved` while no owner is approved.
    static func capture(source: @escaping Source) async throws -> WiltedMacShowSettingCommandFence {
        let session = await source()
        guard !session.isSuperseded else { throw LibraryTransportError.superseded }
        guard let owner = session.owner, !owner.isEmpty else { throw WiltedMacLibraryAccountError.notApproved }
        return WiltedMacShowSettingCommandFence(owner: owner, session: session, source: source)
    }

    /// Throws `superseded` when the owner, generation or session differs from the captured one.
    func check() async throws {
        let session = await source()
        guard !session.isSuperseded, session.owner == owner, session.generation == generation, session.identity == identity else {
            throw LibraryTransportError.superseded
        }
    }
}

/// One process-wide serial chain per underlying store, shared by every show-setting store
/// instance. Actors are reentrant across `await`, so without it two instances (or one instance
/// called twice) could load, compare and save the same state in an interleaved order.
enum WiltedMacShowSettingApplyChain {
    private static let tails = OSAllocatedUnfairLock<[ObjectIdentifier: Task<Void, Never>]>(initialState: [:])

    /// Runs `operation` after every earlier operation on `key` finished, success or failure.
    static func run<T: Sendable>(
        key: ObjectIdentifier, _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task: Task<Result<T, any Error>, Never> = tails.withLock { tails in
            let previous = tails[key]
            let task = Task { () -> Result<T, any Error> in
                await previous?.value
                do { return .success(try await operation()) } catch { return .failure(error) }
            }
            tails[key] = Task { _ = await task.value }
            return task
        }
        return try await task.value.get()
    }
}
