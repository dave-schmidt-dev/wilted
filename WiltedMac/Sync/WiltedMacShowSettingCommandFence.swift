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
        guard let owner = session.owner, !owner.isEmpty else { throw WiltedMacLibraryAccountError.notApproved }
        return WiltedMacShowSettingCommandFence(owner: owner, session: session, source: source)
    }

    /// Throws `superseded` when the owner, generation or session differs from the captured one.
    func check() async throws {
        let session = await source()
        guard session.owner == owner, session.generation == generation, session.identity == identity else {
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
