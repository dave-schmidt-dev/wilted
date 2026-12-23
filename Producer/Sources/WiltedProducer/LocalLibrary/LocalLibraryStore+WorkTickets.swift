import CryptoKit
import Foundation
import SwiftData
import WiltedDomain

/// A running Off-peak foreground attempt is terminal after an uncertain quit.
/// This marker is stored atomically with the running ticket before effects.
public enum WorkTicketForegroundAttemptMarker: String, Codable, Sendable {
    case automaticOffPeak = "foreground-automatic-off-peak-running"
}

extension LocalLibraryStore {
    /// Decodes a persisted work-ticket row, dropping it if its `kind` or
    /// `state` raw value is not one this store recognizes.
    static func decodeWorkTicket(_ record: LocalLibraryCurrentWorkTicketRecord) -> WorkTicket? {
        guard let kind = WorkTicketKind(rawValue: record.kind),
              let state = WorkTicketState(rawValue: record.state) else { return nil }
        return WorkTicket(
            kind: kind, subjectID: record.subjectID, resolvedItemID: record.resolvedItemID,
            requestSequence: record.requestSequence, state: state, attemptCount: record.attemptCount,
            failureKind: record.failureKind, lastFailureMessage: record.lastFailureMessage,
            nextEligibleAt: record.nextEligibleAt.map(Timestamp.init),
            policySnapshot: record.policySnapshot, processingPolicy: record.processingPolicy,
            runID: record.runID, requestedAt: Timestamp(record.requestedAt), updatedAt: Timestamp(record.updatedAt),
            firstDeferredAt: record.firstDeferredAt.map(Timestamp.init), deferralCount: record.deferralCount,
            serviceWaitCount: record.serviceWaitCount
        )
    }

    /// Fetches one ticket through its unique durable key.
    func workTicketRecord(id: String, in context: ModelContext) throws -> LocalLibraryCurrentWorkTicketRecord? {
        var query = FetchDescriptor<LocalLibraryCurrentWorkTicketRecord>(
            predicate: #Predicate { $0.id == id }
        )
        query.fetchLimit = 1
        let records = try context.fetch(query)
        targetedWorkTicketRowsRead += records.count
        return records.first
    }

    /// Reads only the highest sequence row when a caller has no reserved sequence.
    private func highestWorkTicketSequence(in context: ModelContext) throws -> Int {
        var query = FetchDescriptor<LocalLibraryCurrentWorkTicketRecord>(
            sortBy: [SortDescriptor(\.requestSequence, order: .reverse)]
        )
        query.fetchLimit = 1
        let records = try context.fetch(query)
        targetedWorkTicketRowsRead += records.count
        return records.first?.requestSequence ?? 0
    }

    /// All persisted work tickets, in no particular order.
    public func workTickets() throws -> [WorkTicket] {
        let context = ModelContext(container)
        return try context.fetch(FetchDescriptor<LocalLibraryCurrentWorkTicketRecord>())
            .compactMap(Self.decodeWorkTicket)
    }

    /// Whether any recognized ticket is still waiting or running.
    public func hasNonTerminalWorkTickets() throws -> Bool {
        let kindValues = Set(WorkTicketKind.allCases.map(\.rawValue))
        let pending = WorkTicketState.pending.rawValue
        let deferred = WorkTicketState.deferred.rawValue
        let running = WorkTicketState.running.rawValue
        var query = FetchDescriptor<LocalLibraryCurrentWorkTicketRecord>(
            predicate: #Predicate {
                kindValues.contains($0.kind)
                    && ($0.state == pending || $0.state == deferred || $0.state == running)
            }
        )
        query.fetchLimit = 1
        let records = try ModelContext(container).fetch(query)
        targetedWorkTicketRowsRead += records.count
        return !records.isEmpty
    }

    /// The persisted ticket for one `(kind, subjectID)`, or nil if none exists.
    public func workTicket(kind: WorkTicketKind, subjectID: String) throws -> WorkTicket? {
        let id = "\(kind.rawValue)|\(subjectID)"
        let context = ModelContext(container)
        guard let record = try workTicketRecord(id: id, in: context) else { return nil }
        return Self.decodeWorkTicket(record)
    }

    /// Overwrites the ticket matching `ticket.id`, or inserts it if absent.
    /// Unlike `issueWorkTicket`, the caller supplies `requestSequence`
    /// directly -- this is the path state transitions (running, succeeded,
    /// a retry's incremented `attemptCount`) use, not the path that assigns
    /// a ticket its place in the queue.
    @discardableResult
    public func upsertWorkTicket(_ ticket: WorkTicket) throws -> WorkTicket {
        try requireLocalAuthority(for: ticket.kind, subjectID: ticket.subjectID)
        let context = ModelContext(container)
        if let existing = try workTicketRecord(id: ticket.id, in: context) {
            existing.apply(ticket)
        } else {
            context.insert(LocalLibraryCurrentWorkTicketRecord(ticket))
        }
        try context.save()
        return ticket
    }

    /// Finds or creates the ticket for one `(kind, subjectID)`. An existing
    /// ticket -- pending, in flight, or already terminal -- is returned
    /// unchanged; this is a find-or-insert, not a reset. A new ticket's
    /// `requestSequence` is `max(requestSequence) + 1` computed inside the
    /// same fetch-then-save as the insert, so sequence numbers are
    /// monotonic by construction and never assigned by a separate counter
    /// row -- unless `requestSequence` is supplied, in which case the caller
    /// already reserved that number (from the same in-memory high-water mark
    /// this store seeded at bootstrap) and it is used as-is. This is what
    /// lets a preparation request's place in line be decided synchronously,
    /// on the click, while the durable ticket that records it is written
    /// later, from an async context, without a second numbering scheme.
    @discardableResult
    public func issueWorkTicket(
        kind: WorkTicketKind, subjectID: String, resolvedItemID: String? = nil,
        policySnapshot: Data? = nil, processingPolicy: Data? = nil, requestedAt: Timestamp,
        requestSequence: Int? = nil
    ) throws -> WorkTicket {
        try requireLocalAuthority(for: kind, subjectID: subjectID)
        let context = ModelContext(container)
        let id = "\(kind.rawValue)|\(subjectID)"
        if let existing = try workTicketRecord(id: id, in: context) {
            guard let decoded = Self.decodeWorkTicket(existing) else {
                throw LocalLibraryStoreError.invalidPodcastState("corrupt work ticket row")
            }
            return decoded
        }
        let nextSequence: Int
        if let requestSequence {
            nextSequence = requestSequence
        } else {
            nextSequence = try highestWorkTicketSequence(in: context) + 1
        }
        let ticket = WorkTicket(
            kind: kind, subjectID: subjectID, resolvedItemID: resolvedItemID,
            requestSequence: nextSequence, state: .pending, attemptCount: 0,
            policySnapshot: policySnapshot, processingPolicy: processingPolicy,
            requestedAt: requestedAt, updatedAt: requestedAt
        )
        context.insert(LocalLibraryCurrentWorkTicketRecord(ticket))
        try context.save()
        return ticket
    }

    /// Finds-or-inserts the ticket for `(kind, subjectID)` and applies one
    /// state transition to it, in a single actor hop -- the fetch, the
    /// mutation, and the save share no `await` between them. That is what
    /// actually serializes two concurrent transitions for the same subject:
    /// this actor is re-entrant across a suspension point, so a caller that
    /// splits find/mutate/write across separate awaited calls (as
    /// `issueWorkTicket` + `upsertWorkTicket` composed by hand would) lets a
    /// second transition interleave between them and overwrite the first.
    /// Composing the whole thing into one actor call is the fix; relying on
    /// `Task` submission order is not an option, since Swift makes no
    /// ordering guarantee between detached `Task`s.
    ///
    /// Immutable-at-admission fields (`policySnapshot`, `processingPolicy`,
    /// `resolvedItemID`) are only ever set when currently nil. The sole
    /// exception is `readmitWorkTicket`, which atomically replaces them for a
    /// genuinely newer request after an earlier attempt has settled.
    /// `attemptCount` increments only on entry into `.running`, never for a
    /// duplicate `.running` write for the same request sequence.
    ///
    /// Throws `.invalidWorkTicketTransition` rather than silently applying or
    /// silently doing nothing when the requested transition is illegal per
    /// `WorkTicketState.canTransition(to:)` -- e.g. a `.pending` arriving
    /// after the ticket is already `.cancelled`. The caller decides what a
    /// rejection means (typically: log it and move on), but it is never
    /// swallowed inside the store.
    @discardableResult
    public func applyWorkTicketTransition(
        kind: WorkTicketKind,
        subjectID: String,
        requestSequence: Int? = nil,
        resolvedItemID: String? = nil,
        policySnapshot: Data? = nil,
        processingPolicy: Data? = nil,
        to state: WorkTicketState,
        failureKind: String? = nil,
        lastFailureMessage: String? = nil,
        at now: Timestamp
    ) throws -> WorkTicket {
        try transitionWorkTicket(
            kind: kind, subjectID: subjectID, requestSequence: requestSequence,
            resolvedItemID: resolvedItemID, policySnapshot: policySnapshot,
            processingPolicy: processingPolicy, to: state, failureKind: failureKind,
            lastFailureMessage: lastFailureMessage, at: now, reAdmitting: false
        )
    }

    /// attempt ownership prevent a late drain from rewriting a newer transfer.
    /// Ticket and transfer disposition are saved in one local transaction.
    @discardableResult
    public func interruptPodcastDownloadForTermination(
        subjectID: String, requestSequence: Int, attemptCount: Int, at now: Timestamp
    ) throws -> WorkTicket? {
        try requirePodcastEpisodeLocalAdmission(episodeID: ItemID(rawValue: subjectID))
        let context = ModelContext(container)
        let id = "\(WorkTicketKind.podcastDownload.rawValue)|\(subjectID)"
        guard let record = try workTicketRecord(id: id, in: context),
              record.requestSequence == requestSequence, record.attemptCount == attemptCount,
              record.state == WorkTicketState.running.rawValue else { return nil }
        let download = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
            .first { $0.episodeID == subjectID }
        if download?.status == PodcastDownloadStatus.completed.rawValue {
            // The verified file landed before quit interrupted later bookkeeping.
            record.state = WorkTicketState.succeeded.rawValue
            record.failureKind = nil
            record.lastFailureMessage = nil
        } else {
            let exhausted = attemptCount >= 3
            record.state = (exhausted ? WorkTicketState.failed : .pending).rawValue
            record.failureKind = WorkTicketFailure.interrupted.rawValue
            record.lastFailureMessage = "Download interrupted by quit."
            download?.status = PodcastDownloadStatus.failed.rawValue
            download?.failureKind = (exhausted ? PodcastDownloadFailureKind.terminal : .retryable).rawValue
            download?.updatedAt = now.date
        }
        record.updatedAt = now.date
        try context.save()
        return Self.decodeWorkTicket(record)
    }

    /// Resumes only quit-interrupted transfers. Admission counts actual starts;
    /// reconciliation and repeated terminal writes do not spend another attempt.
    public func beginInterruptedPodcastDownloadAttempt(
        subjectID: String, requestSequence: Int, attemptCount: Int,
        claimingDownload: Bool = false, at now: Timestamp
    ) throws -> WorkTicket? {
        try requirePodcastEpisodeLocalAdmission(episodeID: ItemID(rawValue: subjectID))
        let context = ModelContext(container)
        let id = "\(WorkTicketKind.podcastDownload.rawValue)|\(subjectID)"
        guard let record = try workTicketRecord(id: id, in: context),
              record.requestSequence == requestSequence, record.attemptCount == attemptCount,
              record.failureKind == WorkTicketFailure.interrupted.rawValue,
              record.state == WorkTicketState.pending.rawValue || record.state == WorkTicketState.failed.rawValue,
              attemptCount < 3 else { return nil }
        if claimingDownload {
            let download = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
                .first { $0.episodeID == subjectID }
            guard download?.status != PodcastDownloadStatus.queued.rawValue,
                  download?.status != PodcastDownloadStatus.downloading.rawValue else { return nil }
            let claim = try PodcastDownload(episodeID: ItemID(rawValue: subjectID), status: .queued, updatedAt: now)
            if let download {
                download.status = claim.status.rawValue
                download.bytesReceived = 0
                download.expectedByteCount = nil
                download.localURL = nil
                download.contentHash = nil
                download.failureKind = nil
                download.updatedAt = now.date
            } else { context.insert(LocalLibrarySchemaV10Models.PodcastDownloadRecord(claim)) }
        }
        record.state = WorkTicketState.running.rawValue
        record.attemptCount += 1
        record.updatedAt = now.date
        try context.save()
        return Self.decodeWorkTicket(record)
    }

    /// An explicit user request may supersede interruption metadata after it
    /// wins the durable download claim. Claim, newer sequence, and running
    /// admission share one save, so a lost claim or failed save spends nothing.
    public func beginManualInterruptedPodcastDownload(
        subjectID: String, requestSequence: Int, attemptCount: Int, at now: Timestamp
    ) throws -> WorkTicket? {
        try requirePodcastEpisodeLocalAdmission(episodeID: ItemID(rawValue: subjectID))
        let context = ModelContext(container)
        let id = "\(WorkTicketKind.podcastDownload.rawValue)|\(subjectID)"
        guard let record = try workTicketRecord(id: id, in: context),
              var ticket = Self.decodeWorkTicket(record),
              ticket.requestSequence == requestSequence, ticket.attemptCount == attemptCount,
              ticket.failureKind == WorkTicketFailure.interrupted.rawValue else { return nil }
        let download = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastDownloadRecord>())
            .first { $0.episodeID == subjectID }
        guard download?.status != PodcastDownloadStatus.queued.rawValue,
              download?.status != PodcastDownloadStatus.downloading.rawValue else { return nil }
        let claim = try PodcastDownload(episodeID: ItemID(rawValue: subjectID), status: .queued, updatedAt: now)
        if let download {
            download.status = claim.status.rawValue
            download.bytesReceived = 0
            download.expectedByteCount = nil
            download.localURL = nil
            download.contentHash = nil
            download.failureKind = nil
            download.updatedAt = now.date
        } else { context.insert(LocalLibrarySchemaV10Models.PodcastDownloadRecord(claim)) }
        ticket.requestSequence = try highestWorkTicketSequence(in: context) + 1
        ticket.state = .running
        // This sequence is a new user request, whose first transfer is one;
        // previous request attempts cannot exhaust its interruption budget.
        ticket.attemptCount = 1
        ticket.failureKind = nil
        ticket.lastFailureMessage = nil
        ticket.nextEligibleAt = nil
        ticket.runID = nil
        ticket.requestedAt = now
        ticket.updatedAt = now
        record.apply(ticket)
        try context.save()
        return ticket
    }

    func transitionWorkTicket(
        kind: WorkTicketKind,
        subjectID: String,
        requestSequence: Int? = nil,
        resolvedItemID: String? = nil,
        policySnapshot: Data? = nil,
        processingPolicy: Data? = nil,
        to state: WorkTicketState,
        failureKind: String? = nil,
        lastFailureMessage: String? = nil,
        at now: Timestamp,
        reAdmitting: Bool
    ) throws -> WorkTicket {
        try requireLocalAuthority(for: kind, subjectID: subjectID)
        let context = ModelContext(container)
        let id = "\(kind.rawValue)|\(subjectID)"
        let existingRecord = try workTicketRecord(id: id, in: context)

        var ticket: WorkTicket
        if let existingRecord {
            guard let decoded = Self.decodeWorkTicket(existingRecord) else {
                throw LocalLibraryStoreError.invalidPodcastState("corrupt work ticket row")
            }
            ticket = decoded
        } else {
            let nextSequence: Int
            if let requestSequence {
                nextSequence = requestSequence
            } else {
                nextSequence = try highestWorkTicketSequence(in: context) + 1
            }
            ticket = WorkTicket(
                kind: kind, subjectID: subjectID, resolvedItemID: nil,
                requestSequence: nextSequence, state: .pending, attemptCount: 0,
                requestedAt: now, updatedAt: now
            )
        }

        if let requestSequence, requestSequence < ticket.requestSequence {
            // This is a late write from an earlier attempt. It must leave the
            // newer row completely untouched, including its timestamp.
            return ticket
        }
        if let requestSequence, requestSequence > ticket.requestSequence {
            guard reAdmitting else {
                throw LocalLibraryStoreError.invalidWorkTicketTransition(
                    from: ticket.state.rawValue, to: state.rawValue
                )
            }
            // One row remains per key, but every value tied to the old run is
            // discarded before the new admission supplies its policy.
            ticket.requestSequence = requestSequence
            ticket.requestedAt = now
            ticket.state = .pending
            // A newer preparation request is a fresh admission: attempts spent
            // by the superseded request must not count against it. Downloads
            // keep their running total across manual retries.
            if kind != .podcastDownload { ticket.attemptCount = 0 }
            ticket.resolvedItemID = resolvedItemID
            ticket.failureKind = nil
            ticket.lastFailureMessage = nil
            ticket.nextEligibleAt = nil
            ticket.policySnapshot = policySnapshot
            ticket.processingPolicy = processingPolicy
            ticket.runID = nil
            ticket.firstDeferredAt = nil
            ticket.deferralCount = nil
            // A fresh admission starts a fresh outage count.
            ticket.serviceWaitCount = 0
        }

        guard ticket.state.canTransition(to: state) else {
            throw LocalLibraryStoreError.invalidWorkTicketTransition(from: ticket.state.rawValue, to: state.rawValue)
        }

        if kind == .podcastPreparation, ticket.state == .deferred,
           ticket.failureKind == WorkTicketStartupInterruption.interrupted.rawValue {
            // Only the matching generation can start at or after its deadline.
            if state == .pending || (state == .running &&
                (requestSequence != ticket.requestSequence || ticket.nextEligibleAt.map { now < $0 } == true)) {
                return ticket
            }
            if state == .running || state.isTerminal {
                ticket.failureKind = nil
                ticket.lastFailureMessage = nil
                ticket.nextEligibleAt = nil
            }
        }

        if kind == .podcastPreparation, ticket.isSpeechServiceWaiting {
            // Only the speech probe un-parks this ticket (`resumeSpeechServiceWaitingWorkTicket`): a
            // stray pending write must not queue it again. Running or terminal ends the wait.
            if state == .pending { return ticket }
            if state == .running || state.isTerminal {
                ticket.failureKind = nil
                ticket.lastFailureMessage = nil
                ticket.nextEligibleAt = nil
            }
        }

        if ticket.policySnapshot == nil, let policySnapshot { ticket.policySnapshot = policySnapshot }
        if ticket.processingPolicy == nil, let processingPolicy { ticket.processingPolicy = processingPolicy }
        if ticket.resolvedItemID == nil, let resolvedItemID { ticket.resolvedItemID = resolvedItemID }
        if ticket.state == .running, state != .running,
           ticket.failureKind == WorkTicketForegroundAttemptMarker.automaticOffPeak.rawValue {
            ticket.failureKind = nil
            ticket.lastFailureMessage = nil
        }
        if state == .running, ticket.state != .running { ticket.attemptCount += 1 }
        ticket.state = state
        if let failureKind { ticket.failureKind = failureKind }
        if let lastFailureMessage { ticket.lastFailureMessage = lastFailureMessage }
        ticket.updatedAt = now

        if let existingRecord {
            existingRecord.apply(ticket)
        } else {
            context.insert(LocalLibraryCurrentWorkTicketRecord(ticket))
        }
        try context.save()
        return ticket
    }

    /// Idempotent post-open reconciliation folding the pre-V13 removal
    /// representations onto the V13 `removalKind` column.
    ///
    /// Deliberately not a `LocalLibraryMigrationPlan` stage, for the same
    /// reason `reconcileWorkTickets` is not: the V13 stage is `.lightweight`
    /// and cannot transform row values, and this must run on every launch --
    /// an interrupted run can happen on any launch, not just the one that
    /// first opens V13. Each sub-step commits its own `save()` before the
    /// next begins, so a crash partway through leaves already-saved
    /// sub-steps durable, and a second call after a partial or complete
    /// prior one changes nothing further.
    @discardableResult
    public func reconcileEpisodeRemovals() throws -> EpisodeRemovalReconciliation {
        let context = ModelContext(container)

        // 1. A pre-V13 row's only removal evidence was `retiredAt`, so every
        // row that carries one without a `removalKind` yet was retired, not
        // dismissed -- dismissal never left a row behind before this version.
        var backfilledCount = 0
        for record in try context.fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>())
        where record.retiredAt != nil && record.removalKind == nil {
            record.removalKind = PodcastEpisodeRemovalKind.retired.rawValue
            backfilledCount += 1
        }
        try context.save()

        // 2. Fold every dismissal tombstone onto an episode row. Find first,
        // write second, delete the tombstone last in the same save as the
        // write it depends on -- a conflicting insert on this row's
        // `@Attribute(.unique) id` neither throws nor duplicates, it just
        // silently keeps one side, so this never blind-inserts against an id
        // that might already have a row.
        var convertedCount = 0
        let tombstones = try context.fetch(FetchDescriptor<LocalLibrarySchemaV8Models.PodcastEpisodeDismissalRecord>())
        if !tombstones.isEmpty {
            let existingByID = Dictionary(
                uniqueKeysWithValues: try context.fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>())
                    .map { ($0.id, $0) }
            )
            for tombstone in tombstones {
                if let existing = existingByID[tombstone.id] {
                    if existing.removalKind == nil {
                        existing.removalKind = PodcastEpisodeRemovalKind.dismissed.rawValue
                        existing.retiredAt = tombstone.dismissedAt
                    }
                } else {
                    context.insert(LocalLibrarySchemaV13Models.PodcastEpisodeRecord(
                        placeholderForDismissalID: tombstone.id, feedID: tombstone.feedID,
                        title: tombstone.title, dismissedAt: tombstone.dismissedAt
                    ))
                }
                context.delete(tombstone)
                convertedCount += 1
            }
            try context.save()
        }

        return EpisodeRemovalReconciliation(
            backfilledRetirementCount: backfilledCount, convertedDismissalCount: convertedCount
        )
    }
}

extension WorkTicket {
    /// The Cloud request mark stored on a pending preparation ticket, decoded in one place.
    public var cloudPreparationMark: PodcastCloudRequestMark? {
        guard let policySnapshot,
              let snapshot = try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: policySnapshot)
        else { return nil }
        return snapshot.cloudRequest
    }

    /// Whether the stored policy carries a Cloud mark, including one this build
    /// cannot decode. Local recovery must leave such a ticket to the Cloud path.
    public var hasCloudPreparationMark: Bool {
        guard let policySnapshot else { return false }
        if PodcastPreparationPolicySnapshot.hasUnreadableCloudRequest(in: policySnapshot) { return true }
        return cloudPreparationMark != nil
    }

    /// The saved route of a ticket that waits for its own download.
    public var keptPreparationRoute: PodcastKeptPreparationRoute? {
        guard let policySnapshot else { return nil }
        return (try? JSONDecoder().decode(PodcastPreparationPolicySnapshot.self, from: policySnapshot))?
            .keptRoute
    }
}

extension LocalLibraryStore {
    /// The one rule for a Cloud Keep ticket, inside the caller's save. A terminal
    /// row, or a waiting local request with nothing to run on, is readmitted
    /// with the next sequence and the new mark. A live row that already holds a
    /// mark or a saved route keeps it, so it is never started twice. A leftover
    /// terminal download ticket is removed. An unreadable row is left alone and
    /// returns nil, so it can never undo the Keep around it. A Cloud mark is also
    /// refused with nil while a download of the same episode is waiting or running.
    @discardableResult
    static func admitCloudKeepTicket(
        episodeID: String, policySnapshot: Data, processingPolicy: Data? = nil,
        records: [LocalLibraryCurrentWorkTicketRecord], context: ModelContext,
        at requestedAt: Timestamp
    ) -> WorkTicket? {
        let id = "\(WorkTicketKind.podcastPreparation.rawValue)|\(episodeID)"
        let downloadID = "\(WorkTicketKind.podcastDownload.rawValue)|\(episodeID)"
        var downloadIsLive = false
        if let download = records.first(where: { $0.id == downloadID }),
           let decodedDownload = decodeWorkTicket(download) {
            if decodedDownload.state.isTerminal { context.delete(download) } else { downloadIsLive = true }
        }
        let refusesMark = downloadIsLive && (try? JSONDecoder().decode(
            PodcastPreparationPolicySnapshot.self, from: policySnapshot))?.cloudRequest != nil
        let nextSequence = (records.map(\.requestSequence).max() ?? 0) + 1
        if let existing = records.first(where: { $0.id == id }) {
            guard var ticket = decodeWorkTicket(existing) else { return nil }
            let replaceable = ticket.state.isTerminal
                || (ticket.state != .running && !ticket.hasCloudPreparationMark
                    && ticket.keptPreparationRoute == nil)
            guard replaceable else { return ticket }
            guard !refusesMark else { return nil }
            ticket.requestSequence = nextSequence
            ticket.state = .pending
            ticket.attemptCount = 0
            ticket.failureKind = nil
            ticket.lastFailureMessage = nil
            ticket.nextEligibleAt = nil
            ticket.runID = nil
            ticket.firstDeferredAt = nil
            ticket.deferralCount = nil
            ticket.serviceWaitCount = 0
            ticket.policySnapshot = policySnapshot
            ticket.processingPolicy = processingPolicy
            ticket.resolvedItemID = episodeID
            ticket.requestedAt = requestedAt
            ticket.updatedAt = requestedAt
            existing.apply(ticket)
            return ticket
        }
        guard !refusesMark else { return nil }
        let ticket = WorkTicket(
            kind: .podcastPreparation, subjectID: episodeID, resolvedItemID: episodeID,
            requestSequence: nextSequence, state: .pending, attemptCount: 0,
            policySnapshot: policySnapshot, processingPolicy: processingPolicy,
            requestedAt: requestedAt, updatedAt: requestedAt)
        context.insert(LocalLibraryCurrentWorkTicketRecord(ticket))
        return ticket
    }

    /// Arms or re-arms a pending preparation ticket outside a Keep transaction.
    /// Returns the row as it now stands, or nil when it cannot be read.
    @discardableResult
    public func armPreparationTicket(
        episodeID: ItemID, policySnapshot: Data, processingPolicy: Data? = nil,
        at now: Timestamp = Timestamp(Date())
    ) throws -> WorkTicket? {
        try requirePodcastEpisodeLocalAdmission(episodeID: episodeID)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        defer { if context.hasChanges { context.rollback() } }
        let records = try context.fetch(FetchDescriptor<LocalLibraryCurrentWorkTicketRecord>())
        let ticket = Self.admitCloudKeepTicket(
            episodeID: episodeID.rawValue, policySnapshot: policySnapshot,
            processingPolicy: processingPolicy, records: records, context: context, at: now)
        try context.save()
        return ticket
    }
}
