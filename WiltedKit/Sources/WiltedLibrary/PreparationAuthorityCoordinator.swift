import Foundation

/// Crash-recoverable owner handoff. Local journal writes precede every server
/// request; the journal is removed only after a confirmed return acknowledgment.
public actor PreparationAuthorityCoordinator {
    private let journal: PreparationAuthorityJournalStore
    private let transport: any PreparationAuthorityTransport

    public init(journal: PreparationAuthorityJournalStore, transport: any PreparationAuthorityTransport) {
        self.journal = journal; self.transport = transport
    }

    public func requireLocalAdmission() throws { try journal.requireLocalAdmission() }

    /// Freezes new local admission durably, drains existing work, recaptures a
    /// stable feed snapshot, then transfers authority to the server.
    @discardableResult
    public func beginOptIn(
        snapshot initialSnapshot: PreparationAuthoritySnapshot,
        drainLocalWork: @Sendable () async throws -> Void,
        captureStableSnapshot: @Sendable () async throws -> PreparationAuthoritySnapshot
    ) async throws -> PreparationAuthorityScope {
        try journal.requireLocalAdmission()
        let scope = try localScope(matching: initialSnapshot.scope)
        try initialSnapshot.validate(expectedScope: scope)
        let previousGeneration = try journal.confirmedLocalGeneration()
        guard previousGeneration < Int64.max else { throw PreparationAuthorityError.staleJournal }
        let transferID = UUID().uuidString.lowercased()
        let draining = try PreparationAuthorityJournal(generation: previousGeneration + 1,
                                                        phase: .drainingLocal, scope: scope,
                                                        transferID: transferID, snapshot: initialSnapshot)
        try journal.save(draining, expectedGeneration: previousGeneration)
        try await drainLocalWork()
        let stableSnapshot = try await captureStableSnapshot()
        try stableSnapshot.validate(expectedScope: scope)
        let stable = try draining.advancing(to: .preparingCloud, snapshot: stableSnapshot)
        try journal.save(stable, expectedGeneration: draining.generation)
        return try await continueOptIn(stable)
    }

    /// Reconciles opt-in after a lost reply or process restart. The caller
    /// recaptures Local state before the pending transfer can activate.
    @discardableResult
    public func resumeOptIn(
        drainLocalWork: @Sendable () async throws -> Void,
        captureStableSnapshot: @Sendable () async throws -> PreparationAuthoritySnapshot
    ) async throws -> PreparationAuthorityScope {
        guard var pending = try journal.load() else {
            throw PreparationAuthorityError.staleJournal
        }
        let current = try await captureStableSnapshot()
        try current.validate(expectedScope: pending.snapshot.scope)
        if pending.phase == .drainingLocal {
            try await drainLocalWork()
            let stable = try await captureStableSnapshot()
            try stable.validate(expectedScope: pending.scope)
            let prepared = try pending.advancing(to: .preparingCloud, snapshot: stable)
            try journal.save(prepared, expectedGeneration: pending.generation)
            pending = prepared
        } else if pending.phase == .preparingCloud {
            guard current.digest == pending.snapshot.digest && current.recordCount == pending.snapshot.recordCount else {
                throw PreparationAuthorityError.snapshotMismatch
            }
        } else {
            throw PreparationAuthorityError.staleJournal
        }
        return try await continueOptIn(pending)
    }

    /// Checks that a recovered active epoch still belongs to this transfer.
    public func confirmCloudAuthority() async throws -> PreparationAuthorityState {
        guard let current = try journal.load(), current.phase == .activeCloud else {
            throw PreparationAuthorityError.localWorkFrozen
        }
        let reply = try await exchange(.init(operation: .status, scope: current.scope))
        guard reply.state.phase == .activeCloud, reply.state.scope == current.scope,
              reply.state.transferID == current.transferID, reply.state.journalID == current.journalID,
              reply.state.journalGeneration == current.generation,
              reply.state.snapshotDigest == current.snapshot.digest,
              reply.state.snapshotCount == current.snapshot.recordCount else {
            throw PreparationAuthorityError.staleJournal
        }
        return reply.state
    }

    /// Freezes server admission first, imports its exact high-water snapshot,
    /// and restores Local only after the server confirms the return.
    @discardableResult
    public func returnToLocal(
        applySnapshot: @Sendable (PreparationAuthoritySnapshot) async throws -> Void
    ) async throws -> PreparationAuthorityScope {
        guard let current = try journal.load(), current.phase == .activeCloud else {
            throw PreparationAuthorityError.localWorkFrozen
        }
        let returning = try current.advancing(to: .returningLocal)
        try journal.save(returning, expectedGeneration: current.generation)
        return try await finishReturn(from: returning, applySnapshot: applySnapshot)
    }

    /// Resumes either a lost freeze reply or a lost final acknowledgment.
    @discardableResult
    public func resumeReturn(
        applySnapshot: @Sendable (PreparationAuthoritySnapshot) async throws -> Void
    ) async throws -> PreparationAuthorityScope {
        guard let pending = try journal.load() else { throw PreparationAuthorityError.staleJournal }
        switch pending.phase {
        case .returningLocal:
            return try await finishReturn(from: pending, applySnapshot: applySnapshot)
        case .applyingLocal:
            try await applySnapshot(pending.snapshot)
            return try await acknowledgeReturn(pending)
        case .preparingCloud, .drainingLocal, .activeCloud:
            throw PreparationAuthorityError.staleJournal
        }
    }

    /// Worker claim is accepted only by the server's current scope and epoch.
    public func claim(claimID: String, episodeID: String, intentID: String) async throws -> PreparationAuthorityClaim {
        guard let current = try journal.load(), current.phase == .activeCloud else {
            throw PreparationAuthorityError.localWorkFrozen
        }
        let reply = try await exchange(.init(operation: .claim, scope: current.scope,
                                             claimID: claimID,
                                             episodeID: episodeID, intentID: intentID))
        guard reply.state.scope == current.scope, reply.state.phase == .activeCloud,
              reply.state.journalGeneration == current.generation,
              let token = reply.claimToken else { throw PreparationAuthorityError.staleEpoch }
        return PreparationAuthorityClaim(claimID: claimID, token: token)
    }

    /// Publication rechecks authority after the work completes, so a claim
    /// made before a freeze cannot publish after a handback starts.
    public func publish(claimID: String, claimToken: String, revisionID: String) async throws {
        guard let current = try journal.load(), current.phase == .activeCloud else {
            throw PreparationAuthorityError.localWorkFrozen
        }
        let reply = try await exchange(.init(operation: .publish, scope: current.scope,
                                             claimID: claimID, claimToken: claimToken,
                                             revisionID: revisionID))
        guard reply.state.scope == current.scope, reply.state.phase == .activeCloud,
              reply.state.journalGeneration == current.generation else {
            throw PreparationAuthorityError.staleEpoch
        }
    }

    private func continueOptIn(_ pending: PreparationAuthorityJournal) async throws -> PreparationAuthorityScope {
        let initial = try await exchange(.init(operation: .beginOptIn, scope: pending.scope,
                                               journalID: pending.journalID, journalGeneration: pending.generation,
                                               transferID: pending.transferID, snapshot: pending.snapshot))
        try requireAccepted(initial)
        if initial.state.phase == .activeCloud {
            return try await recordCloudActivation(initial.state, from: pending)
        }
        guard initial.state.phase == .frozenToCloud, initial.state.scope == pending.scope,
              initial.state.transferID == pending.transferID, initial.state.journalID == pending.journalID,
              initial.state.journalGeneration == pending.generation,
              initial.state.snapshotDigest == pending.snapshot.digest,
              initial.state.snapshotCount == pending.snapshot.recordCount else {
            throw PreparationAuthorityError.snapshotMismatch
        }
        let reply = try await exchange(.init(operation: .activateOptIn, scope: pending.scope,
                                             journalID: pending.journalID, journalGeneration: pending.generation,
                                             transferID: pending.transferID, snapshotDigest: pending.snapshot.digest,
                                             snapshotCount: pending.snapshot.recordCount))
        try requireAccepted(reply)
        return try await recordCloudActivation(reply.state, from: pending)
    }

    private func recordCloudActivation(_ state: PreparationAuthorityState,
                                       from pending: PreparationAuthorityJournal) async throws -> PreparationAuthorityScope {
        let activeScope = try pending.scope.advancingEpoch()
        guard pending.generation < Int64.max else { throw PreparationAuthorityError.staleJournal }
        let activeSnapshot = try pending.snapshot.rebinding(to: activeScope)
        guard state.phase == .activeCloud, state.scope == activeScope,
              state.transferID == pending.transferID, state.journalID == pending.journalID,
              state.journalGeneration == pending.generation + 1,
              state.snapshotDigest == activeSnapshot.digest,
              state.snapshotCount == activeSnapshot.recordCount else { throw PreparationAuthorityError.staleEpoch }
        let active = try pending.advancing(to: .activeCloud, scope: activeScope, snapshot: activeSnapshot)
        try journal.save(active, expectedGeneration: pending.generation)
        return activeScope
    }

    private func finishReturn(
        from pending: PreparationAuthorityJournal,
        applySnapshot: @Sendable (PreparationAuthoritySnapshot) async throws -> Void
    ) async throws -> PreparationAuthorityScope {
        let reply = try await exchange(.init(operation: .beginReturn, scope: pending.scope,
                                             journalID: pending.journalID, journalGeneration: pending.generation,
                                             transferID: pending.transferID))
        try requireAccepted(reply)
        guard reply.state.phase == .frozenToLocal, reply.state.scope == pending.scope,
              reply.state.transferID == pending.transferID, reply.state.journalID == pending.journalID,
              reply.state.journalGeneration == pending.generation,
              let snapshot = reply.snapshot, snapshot.scope == pending.scope,
              reply.state.snapshotDigest == snapshot.digest,
              reply.state.snapshotCount == snapshot.recordCount else {
            throw PreparationAuthorityError.snapshotMismatch
        }
        try Self.validateHandbackContinuity(from: pending.snapshot, to: snapshot)
        let applying = try pending.advancing(to: .applyingLocal, snapshot: snapshot)
        try journal.save(applying, expectedGeneration: pending.generation)
        try await applySnapshot(snapshot)
        return try await acknowledgeReturn(applying)
    }

    private func acknowledgeReturn(_ pending: PreparationAuthorityJournal) async throws -> PreparationAuthorityScope {
        guard pending.phase == .applyingLocal else { throw PreparationAuthorityError.staleJournal }
        let reply = try await exchange(.init(operation: .finishReturn, scope: pending.scope,
                                             journalID: pending.journalID, journalGeneration: pending.generation,
                                             transferID: pending.transferID, snapshot: pending.snapshot))
        try requireAccepted(reply)
        let localScope = try pending.scope.advancingEpoch()
        guard reply.state.phase == .local, reply.state.scope == localScope else {
            throw PreparationAuthorityError.staleEpoch
        }
        guard let confirmedGeneration = reply.state.journalGeneration else {
            throw PreparationAuthorityError.staleJournal
        }
        guard pending.generation < Int64.max,
              reply.state.journalID == pending.journalID,
              confirmedGeneration == pending.generation + 1 else {
            throw PreparationAuthorityError.staleJournal
        }
        try journal.removeAfterConfirmedLocal(pending.journalID, confirmedGeneration: confirmedGeneration,
                                              localScope: localScope)
        return localScope
    }

    private func localScope(matching requested: PreparationAuthorityScope) throws -> PreparationAuthorityScope {
        guard let confirmed = try journal.confirmedLocalScope() else {
            guard requested.epoch == 0 else { throw PreparationAuthorityError.staleEpoch }
            return requested
        }
        guard confirmed.ownerID == requested.ownerID, confirmed.projectID == requested.projectID,
              confirmed.producerID == requested.producerID, confirmed.feedID == requested.feedID,
              confirmed.protocolVersion == requested.protocolVersion, confirmed.epoch == requested.epoch else {
            throw PreparationAuthorityError.staleEpoch
        }
        return confirmed
    }

    private func exchange(_ request: PreparationAuthorityRequest) async throws -> PreparationAuthorityReply {
        let reply = try await transport.send(request)
        try reply.validate()
        guard reply.accepted else { throw PreparationAuthorityError.serverRejected(reply.errorCode ?? "rejected") }
        return reply
    }

    private func requireAccepted(_ reply: PreparationAuthorityReply) throws {
        guard reply.accepted else { throw PreparationAuthorityError.serverRejected(reply.errorCode ?? "rejected") }
    }

    /// A return may add cloud-admitted identities and resolve duplicate holds,
    /// but it cannot drop a transferred identity, alter its matching fingerprint,
    /// erase a prior exclusion, or silently clear a duplicate decision.
    private static func validateHandbackContinuity(
        from baseline: PreparationAuthoritySnapshot, to returned: PreparationAuthoritySnapshot
    ) throws {
        try baseline.validate()
        try returned.validate(expectedScope: baseline.scope)
        let initial = Dictionary(uniqueKeysWithValues: baseline.records.compactMap { record in
            record.episode.map { ($0.episodeID, $0) }
        })
        let final = Dictionary(uniqueKeysWithValues: returned.records.compactMap { record in
            record.episode.map { ($0.episodeID, $0) }
        })
        guard Set(initial.keys).isSubset(of: Set(final.keys)) else {
            throw PreparationAuthorityError.snapshotMismatch
        }
        for (episodeID, before) in initial {
            guard let after = final[episodeID],
                  before.fingerprint == after.fingerprint,
                  before.publishedAtMilliseconds == after.publishedAtMilliseconds,
                  before.durationMilliseconds == after.durationMilliseconds,
                  before.byteCount == after.byteCount,
                  before.eligibility != .excluded || after.eligibility == .excluded else {
                throw PreparationAuthorityError.snapshotMismatch
            }
            if before.duplicateState != .none {
                let resolved = after.duplicateState == .same || after.duplicateState == .different
                guard after.duplicateState == .held || resolved else {
                    throw PreparationAuthorityError.snapshotMismatch
                }
            }
            if before.duplicateState == .different,
               after.duplicateState != .different && after.duplicateState != .same {
                throw PreparationAuthorityError.snapshotMismatch
            }
        }
    }
}

public struct PreparationAuthorityClaim: Equatable, Sendable {
    public let claimID: String
    public let token: String
}
