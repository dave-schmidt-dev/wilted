import Foundation
import SwiftData
import WiltedDomain

extension LocalLibraryStore {
    #if DEBUG
    /// Narrow test seam for exercising a ticket-local recovery error through
    /// the app bootstrap path. Production leaves this nil.
    @_spi(Testing) public nonisolated(unsafe) static var workTicketReconciliationFailureForTesting:
        (@Sendable (WorkTicketReconciliationStep, String) -> Bool)?

    private struct InjectedWorkTicketReconciliationFailure: Error {}

    private static func injectWorkTicketReconciliationFailure(
        for step: WorkTicketReconciliationStep, subjectID: String
    ) throws {
        if workTicketReconciliationFailureForTesting?(step, subjectID) == true {
            throw InjectedWorkTicketReconciliationFailure()
        }
    }
    #endif

    /// A recoverable unit of launch-time ticket repair.
    public enum WorkTicketReconciliationStep: String, Equatable, Sendable, CaseIterable {
        case importingDeferrals
        case adoptingDownloads
        case closingInterruptedRuns
        case collapsingDuplicates
        case pruningTickets

        public var startupAction: String {
            switch self {
            case .importingDeferrals: "importing deferred preparations"
            case .adoptingDownloads: "adopting downloads"
            case .closingInterruptedRuns: "closing interrupted requests"
            case .collapsingDuplicates: "collapsing duplicate requests"
            case .pruningTickets: "removing expired requests"
            }
        }
    }

    /// One live reconciliation update. `done` is reported both before and
    /// after a step so a zero-item step is still visible to the caller.
    public struct WorkTicketReconciliationProgress: Equatable, Sendable {
        public let step: WorkTicketReconciliationStep
        public let done: Int
        public let total: Int

        public init(step: WorkTicketReconciliationStep, done: Int, total: Int) {
            self.step = step
            self.done = done
            self.total = total
        }
    }

    /// A single ticket that could not be recovered. Reconciliation records it
    /// and continues so one malformed row cannot strand the rest of the queue.
    public struct WorkTicketReconciliationError: Equatable, Sendable {
        public let step: WorkTicketReconciliationStep
        public let subjectID: String
        public let message: String

        public init(step: WorkTicketReconciliationStep, subjectID: String, message: String) {
            self.step = step
            self.subjectID = subjectID
            self.message = message
        }
    }

    /// Atomically admits a newer request into the durable row for this
    /// `(kind, subjectID)`. A newer sequence supersedes the prior attempt in
    /// place: it replaces both policy values, clears terminal/run metadata,
    /// and then applies `state`. A late write carrying an older sequence is a
    /// no-op, so an earlier attempt cannot overwrite this admission.
    ///
    /// Within one request sequence, ordinary forward-only transition rules
    /// still apply and policy remains immutable. Callers must use this only
    /// when they have accepted a genuinely new request.
    @discardableResult
    public func readmitWorkTicket(
        kind: WorkTicketKind,
        subjectID: String,
        requestSequence: Int,
        resolvedItemID: String? = nil,
        policySnapshot: Data? = nil,
        processingPolicy: Data? = nil,
        failureKind: String? = nil,
        to state: WorkTicketState,
        at now: Timestamp
    ) throws -> WorkTicket {
        try transitionWorkTicket(
            kind: kind, subjectID: subjectID, requestSequence: requestSequence,
            resolvedItemID: resolvedItemID, policySnapshot: policySnapshot,
            processingPolicy: processingPolicy, to: state, failureKind: failureKind,
            lastFailureMessage: nil, at: now, reAdmitting: true
        )
    }


    /// Idempotent post-open bootstrap for the work-ticket queue.
    ///
    /// Deliberately not a `LocalLibraryMigrationPlan` stage: every stage there
    /// is `.lightweight` and cannot transform row values, and this must run on
    /// *every* launch rather than once per schema version -- an interrupted
    /// run can happen on any launch, not just the one that first opens V12.
    /// Mirrors `reconcilePodcastStateV10`'s shape: each numbered sub-step below
    /// commits its own `save()` before the next begins, so a crash partway
    /// through leaves already-saved sub-steps durable instead of rolled back
    /// together, and a second call after a partial (or complete) prior one
    /// changes nothing further.
    ///
    /// `sequenceFloor` is the caller's own pre-V12 request-sequence counter,
    /// read once from preferences before this call. New allocations go above
    /// the highest existing sequence and this floor. Imported requests with
    /// an assigned sequence keep their original place.
    @discardableResult
    public func reconcileWorkTickets(
        now: Timestamp,
        sequenceFloor: Int,
        importedDeferrals: [WorkTicketImportedDeferral],
        progress: (@Sendable (WorkTicketReconciliationProgress) -> Void)? = nil
    ) throws -> WorkTicketReconciliation {
        let productionLocalAdmission = try requirePodcastStoreLocalAdmissionIfProduction()
        let context = ModelContext(container)
        var errors: [WorkTicketReconciliationError] = []

        func report(_ step: WorkTicketReconciliationStep, _ done: Int, _ total: Int) {
            progress?(WorkTicketReconciliationProgress(step: step, done: done, total: total))
        }

        func recordFailure(_ error: Error, step: WorkTicketReconciliationStep, subjectID: String) {
            errors.append(WorkTicketReconciliationError(
                step: step, subjectID: subjectID, message: String(describing: error)
            ))
        }

        // 1. Import deferrals. Only a matching preference can complete a
        // bare reservation. An admitted or settled ticket already owns its
        // settings and is kept even when the preference still exists.
        var importedCount = 0
        var skippedDeferralSubjectIDs: Set<String> = []
        report(.importingDeferrals, 0, importedDeferrals.count)
        for (index, deferral) in importedDeferrals.enumerated() {
            try Task.checkCancellation()
            defer { report(.importingDeferrals, index + 1, importedDeferrals.count) }
            do {
                #if DEBUG
                try Self.injectWorkTicketReconciliationFailure(for: .importingDeferrals, subjectID: deferral.subjectID)
                #endif
                if !productionLocalAdmission {
                    try requirePodcastEpisodeLocalAdmission(episodeID: ItemID(rawValue: deferral.subjectID))
                }
                let id = "\(WorkTicketKind.podcastPreparation.rawValue)|\(deferral.subjectID)"
                let records = try context.fetch(FetchDescriptor<LocalLibrarySchemaV22Models.WorkTicketRecord>())
                if let existing = records.first(where: { $0.id == id }) {
                    guard existing.state == WorkTicketState.pending.rawValue, existing.attemptCount == 0,
                          existing.requestSequence == deferral.requestSequence,
                          existing.policySnapshot == nil, existing.processingPolicy == nil,
                          let snapshot = deferral.policySnapshot, let processing = deferral.processingPolicy else {
                        // Only a bare pending reservation still needs this job's policy; an
                        // admitted or settled ticket already owns its settings.
                        if existing.state == WorkTicketState.pending.rawValue, existing.attemptCount == 0,
                           existing.policySnapshot == nil, existing.processingPolicy == nil,
                           deferral.policySnapshot != nil, deferral.processingPolicy != nil {
                            skippedDeferralSubjectIDs.insert(deferral.subjectID)
                        }
                        continue
                    }
                    existing.policySnapshot = snapshot
                    existing.processingPolicy = processing
                    if let deadline = deferral.nextEligibleAt?.date,
                       existing.nextEligibleAt.map({ $0 < deadline }) ?? true {
                        existing.nextEligibleAt = deadline
                    }
                    existing.updatedAt = now.date
                    importedCount += 1
                    continue
                }
                let nextSequence = deferral.requestSequence
                    ?? (max(records.map(\.requestSequence).max() ?? 0, sequenceFloor) + 1)
                let ticket = WorkTicket(
                    kind: .podcastPreparation, subjectID: deferral.subjectID,
                    requestSequence: nextSequence, state: .pending, attemptCount: 0,
                    nextEligibleAt: deferral.nextEligibleAt,
                    policySnapshot: deferral.policySnapshot, processingPolicy: deferral.processingPolicy,
                    requestedAt: now, updatedAt: now
                )
                context.insert(LocalLibrarySchemaV22Models.WorkTicketRecord(ticket))
                importedCount += 1
            } catch {
                recordFailure(error, step: .importingDeferrals, subjectID: deferral.subjectID)
            }
        }
        try context.save()

        // 2. Adopt orphan downloads. A subject that already has a ticket is
        // left untouched -- this only fills a gap left by a pre-ticket launch
        // or a launch that died before it could issue one.
        var adoptedCount = 0
        var seenSubjects: Set<String> = []
        let orphanedDownloads = try (unfinishedPodcastDownloads() + resumablePodcastDownloads()).filter {
            seenSubjects.insert($0.episodeID.rawValue).inserted
        }
        report(.adoptingDownloads, 0, orphanedDownloads.count)
        for (index, download) in orphanedDownloads.enumerated() {
            try Task.checkCancellation()
            let subjectID = download.episodeID.rawValue
            defer { report(.adoptingDownloads, index + 1, orphanedDownloads.count) }
            do {
                #if DEBUG
                try Self.injectWorkTicketReconciliationFailure(for: .adoptingDownloads, subjectID: subjectID)
                #endif
                if !productionLocalAdmission { try requirePodcastEpisodeLocalAdmission(episodeID: download.episodeID) }
                let id = "\(WorkTicketKind.podcastDownload.rawValue)|\(subjectID)"
                let records = try context.fetch(FetchDescriptor<LocalLibrarySchemaV22Models.WorkTicketRecord>())
                guard !records.contains(where: { $0.id == id }) else { continue }
                let nextSequence = max(records.map(\.requestSequence).max() ?? 0, sequenceFloor) + 1
                let ticket = WorkTicket(
                    kind: .podcastDownload, subjectID: subjectID,
                    requestSequence: nextSequence, state: .pending, attemptCount: 0,
                    failureKind: download.failureKind?.rawValue,
                    requestedAt: now, updatedAt: now
                )
                context.insert(LocalLibrarySchemaV22Models.WorkTicketRecord(ticket))
                adoptedCount += 1
            } catch {
                recordFailure(error, step: .adoptingDownloads, subjectID: subjectID)
            }
        }
        try context.save()

        // 3. Close interrupted runs. Every ticket at `running` belonged to a
        // process this one is not -- this process has started none -- the
        // same argument `closeInterruptedPreparationRuns` already makes for
        // the preparation journal. A run left `.retryable` or unclassified
        // gets another attempt; one already marked `.terminal`, or that has
        // now exhausted the retry bound, is closed as failed instead.
        var closedCount = 0
        let runningRecords = try context.fetch(FetchDescriptor<LocalLibrarySchemaV22Models.WorkTicketRecord>())
            .filter { $0.state == WorkTicketState.running.rawValue }
        report(.closingInterruptedRuns, 0, runningRecords.count)
        for (index, record) in runningRecords.enumerated() {
            try Task.checkCancellation()
            defer { report(.closingInterruptedRuns, index + 1, runningRecords.count) }
            do {
                #if DEBUG
                try Self.injectWorkTicketReconciliationFailure(for: .closingInterruptedRuns, subjectID: record.subjectID)
                #endif
                if !productionLocalAdmission,
                   let kind = WorkTicketKind(rawValue: record.kind), kind != .articlePreparation {
                    try requirePodcastEpisodeLocalAdmission(episodeID: ItemID(rawValue: record.subjectID))
                }
                let quitInterruptedDownload = record.kind == WorkTicketKind.podcastDownload.rawValue
                    && record.failureKind == WorkTicketFailure.interrupted.rawValue
                let isPreparation = record.kind != WorkTicketKind.podcastDownload.rawValue
                let uncertainForegroundPreparation = record.kind == WorkTicketKind.podcastPreparation.rawValue
                    && record.failureKind == WorkTicketForegroundAttemptMarker.automaticOffPeak.rawValue
                // An admitted preparation run already spent its one attempt
                // when it entered `.running`, so closing it adds none. A
                // download still counts the interrupted start it never
                // recorded, exactly as before.
                let attemptCount = record.attemptCount + (quitInterruptedDownload || isPreparation ? 0 : 1)
                let isTerminalClassification = record.failureKind == PodcastDownloadFailureKind.terminal.rawValue
                // A resume after `deferRunningWorkTicket` spends an attempt
                // though nothing failed, so waits do not count toward the bound.
                let failedAttempts = attemptCount - (record.deferralCount ?? 0)
                let exhausted: Bool
                if isPreparation {
                    exhausted = failedAttempts >= WorkTicket.maximumPreparationWorkerAttempts
                } else if quitInterruptedDownload {
                    exhausted = attemptCount >= 3
                } else {
                    exhausted = failedAttempts > 3
                }
                var committedForegroundSuccess = false
                if uncertainForegroundPreparation {
                    do {
                        committedForegroundSuccess = try hasCommittedForegroundPreparationSuccess(record)
                    } catch {
                        // The saved outcome cannot be proved. Close this one
                        // attempt as interrupted and keep reconciling the rest.
                        recordFailure(error, step: .closingInterruptedRuns, subjectID: record.subjectID)
                    }
                }
                if committedForegroundSuccess {
                    record.state = WorkTicketState.succeeded.rawValue
                    record.failureKind = nil
                    record.lastFailureMessage = nil
                } else if isTerminalClassification || uncertainForegroundPreparation || exhausted {
                    record.state = WorkTicketState.failed.rawValue
                    record.failureKind = WorkTicketFailure.interrupted.rawValue
                    if uncertainForegroundPreparation {
                        record.lastFailureMessage = "Automatic preparation was interrupted after Wilted quit."
                    }
                } else {
                    record.state = WorkTicketState.pending.rawValue
                }
                record.attemptCount = attemptCount
                record.updatedAt = now.date
                closedCount += 1
            } catch {
                recordFailure(error, step: .closingInterruptedRuns, subjectID: record.subjectID)
            }
        }
        try context.save()

        // 3.5. Collapse article-preparation duplicates that share a resolved
        // identity. `subjectID` is the draft URL's `ItemID` -- a stable
        // request key at intake, before extraction has run -- so two
        // requests pasted from different draft URLs (a redirect, tracking
        // parameters, an advertised-feed link and the article link it
        // advertises) can both resolve to the same canonical article and end
        // up as two distinct tickets once `resolvedItemID` is known. Only one
        // of those is doing real work; the rest are closed here rather than
        // left to run the GPU pipeline twice for one article. The ticket with
        // the highest `requestSequence` (the most recently requested, and by
        // construction the one whose in-process run -- if any -- is still
        // live) is kept; every other non-terminal duplicate is cancelled. A
        // duplicate already terminal is left alone: it already stopped doing
        // work, and step 4 below prunes it in due course.
        var collapsedCount = 0
        let articleRecords: [LocalLibrarySchemaV22Models.WorkTicketRecord] = try context.fetch(
            FetchDescriptor<LocalLibrarySchemaV22Models.WorkTicketRecord>()
        )
        .filter { $0.kind == WorkTicketKind.articlePreparation.rawValue }
        let groupedByResolution = Dictionary(grouping: articleRecords.filter { $0.resolvedItemID != nil }) {
            $0.resolvedItemID!
        }
        let duplicateRecords = groupedByResolution.values.flatMap { group -> [LocalLibrarySchemaV22Models.WorkTicketRecord] in
            guard group.count > 1, let canonical = group.max(by: { $0.requestSequence < $1.requestSequence }) else {
                return []
            }
            return group.filter { record in
                record.id != canonical.id
                    && (WorkTicketState(rawValue: record.state).map { !$0.isTerminal && $0.canTransition(to: .cancelled) } ?? false)
            }
        }
        report(.collapsingDuplicates, 0, duplicateRecords.count)
        for (index, record) in duplicateRecords.enumerated() {
            try Task.checkCancellation()
            defer { report(.collapsingDuplicates, index + 1, duplicateRecords.count) }
            do {
                #if DEBUG
                try Self.injectWorkTicketReconciliationFailure(for: .collapsingDuplicates, subjectID: record.subjectID)
                #endif
                record.state = WorkTicketState.cancelled.rawValue
                record.updatedAt = now.date
                collapsedCount += 1
            } catch {
                recordFailure(error, step: .collapsingDuplicates, subjectID: record.subjectID)
            }
        }
        try context.save()

        // 4. Prune terminal tickets older than 30 days, per kind, always
        // keeping at least the newest 50 of that kind regardless of age.
        var prunedCount = 0
        let cutoff = now.date.addingTimeInterval(-30 * 24 * 60 * 60)
        let allRecords = try context.fetch(FetchDescriptor<LocalLibrarySchemaV22Models.WorkTicketRecord>())
        var recordsToPrune: [LocalLibrarySchemaV22Models.WorkTicketRecord] = []
        for kind in WorkTicketKind.allCases {
            let terminalRecords = allRecords
                .filter { $0.kind == kind.rawValue && (WorkTicketState(rawValue: $0.state)?.isTerminal ?? false) }
                .sorted { $0.updatedAt > $1.updatedAt }
            guard terminalRecords.count > 50 else { continue }
            recordsToPrune += terminalRecords.dropFirst(50).filter { $0.updatedAt < cutoff }
        }
        report(.pruningTickets, 0, recordsToPrune.count)
        for (index, record) in recordsToPrune.enumerated() {
            try Task.checkCancellation()
            defer { report(.pruningTickets, index + 1, recordsToPrune.count) }
            do {
                #if DEBUG
                try Self.injectWorkTicketReconciliationFailure(for: .pruningTickets, subjectID: record.subjectID)
                #endif
                if !productionLocalAdmission,
                   let kind = WorkTicketKind(rawValue: record.kind), kind != .articlePreparation {
                    try requirePodcastEpisodeLocalAdmission(episodeID: ItemID(rawValue: record.subjectID))
                }
                context.delete(record)
                prunedCount += 1
            } catch {
                recordFailure(error, step: .pruningTickets, subjectID: record.subjectID)
            }
        }
        try context.save()

        // 5. The sequence floor itself is reseeded by construction: every new
        // ticket issued in steps 1-2 above already took `sequenceFloor` into
        // account when allocating its `requestSequence`, so no further store
        // action is needed here. Reading the preferences counter once and
        // deleting it afterward is the caller's job -- it is process-local
        // preferences state, not library content this actor owns.
        return WorkTicketReconciliation(
            importedDeferralCount: importedCount, adoptedDownloadCount: adoptedCount,
            closedRunCount: closedCount, collapsedDuplicateCount: collapsedCount, prunedCount: prunedCount,
            skippedDeferralSubjectIDs: skippedDeferralSubjectIDs,
            errors: errors
        )
    }

    /// A current result produced after the recorded run start proves the
    /// foreground attempt committed before the process exited.
    private func hasCommittedForegroundPreparationSuccess(
        _ record: LocalLibrarySchemaV22Models.WorkTicketRecord
    ) throws -> Bool {
        guard let itemID = try? ItemID(rawValue: record.subjectID),
              let attempt = try? PreparationAttemptIdentity(
                  requestSequence: record.requestSequence, attemptCount: record.attemptCount
              ) else { return false }
        let journal = try preparationJournal(
            for: PodcastPreparationPipeline.requestID(for: itemID), attempt: attempt
        )
        let startedAt = journal.first?.status.emittedAt ?? Timestamp(record.updatedAt)
        guard let ready = try readyRevision(for: itemID),
              let outcome = try preparationOutcome(for: itemID, revisionID: ready.revision.revisionID),
              outcome.eligibility == .current,
              outcome.producedAt >= startedAt else { return false }
        return true
    }

}
