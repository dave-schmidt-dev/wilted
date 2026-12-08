import CryptoKit
import Foundation
import SwiftData
import XCTest
import WiltedDomain
@testable import WiltedProducer

extension LocalLibraryStoreTests {
    // MARK: - V12 work tickets

    /// Step 1 done-condition: a V11 fixture opens at V12 and every prior row
    /// reads back intact -- the new work-ticket table must be purely
    /// additive.
    func testV11FixtureOpensAtV12WithPriorRowsIntact() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let episodeID = try ItemID(rawValue: "item-" + String(repeating: "7", count: 64))
        let revisionID = try RevisionID(rawValue: "rev-v11-fixture")
        let download = try PodcastDownload(
            episodeID: episodeID, status: .completed, bytesReceived: 512, expectedByteCount: 512,
            localURL: URL(fileURLWithPath: "/tmp/v11-fixture.m4a"),
            contentHash: "sha256:" + String(repeating: "7", count: 64),
            updatedAt: Timestamp(Date(timeIntervalSince1970: 1_700_002_000))
        )
        let journalEntry = try succeededPreparationEntry(
            itemID: episodeID, revisionID: revisionID, requestID: "podcast-prepare|\(episodeID.rawValue)",
            fingerprint: "fp-v11-fixture", at: 1_700_002_100
        )

        try LocalLibraryStore.createV11MigrationFixture(at: url, downloads: [download], preparationEntries: [journalEntry])

        let migrated = try LocalLibraryStore(url: url)
        let inspection = try await migrated.inspect()
        XCTAssertEqual(inspection.schemaVersion, .current, "the migration plan must carry a V11 store to the current schema")

        let migratedDownload = try await migrated.download(for: episodeID)
        XCTAssertEqual(migratedDownload, download, "the pre-existing download row must survive the lightweight migration")

        let migratedJournal = try await migrated.preparationJournal(for: journalEntry.requestID)
        XCTAssertEqual(migratedJournal.count, 1, "the pre-existing preparation journal row must survive the lightweight migration")
        XCTAssertEqual(migratedJournal.first?.id, journalEntry.id)

        let tickets = try await migrated.workTickets()
        XCTAssertTrue(tickets.isEmpty, "a freshly migrated V11 store must not fabricate any work tickets")
    }

    /// Step 2 done-conditions: two issues against one store return 1 then 2,
    /// and a re-issue for the same subject returns the existing row rather
    /// than a second one. `upsertWorkTicket` is exercised separately for the
    /// state-transition path it is meant for.
    func testIssueWorkTicketAllocatesMonotonicSequenceAndReissueReturnsExistingRow() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let requestedAt = Timestamp(Date(timeIntervalSince1970: 1_700_003_000))

        let first = try await store.issueWorkTicket(kind: .podcastDownload, subjectID: "episode-1", requestedAt: requestedAt)
        let second = try await store.issueWorkTicket(kind: .podcastPreparation, subjectID: "episode-1", requestedAt: requestedAt)
        XCTAssertEqual(first.requestSequence, 1)
        XCTAssertEqual(second.requestSequence, 2)
        XCTAssertNotEqual(first.id, second.id, "different kinds for the same subject are different tickets")

        let reissued = try await store.issueWorkTicket(kind: .podcastDownload, subjectID: "episode-1", requestedAt: requestedAt)
        XCTAssertEqual(reissued.requestSequence, first.requestSequence, "a re-issue must return the existing row, not allocate a new sequence number")
        XCTAssertEqual(reissued, first)

        let tickets = try await store.workTickets()
        XCTAssertEqual(tickets.count, 2, "the re-issue must not have inserted a duplicate row")

        // upsertWorkTicket drives the state-transition path: caller-supplied
        // fields overwrite in place, keyed by id, without touching sequence
        // allocation.
        var running = first
        running.state = .running
        running.attemptCount = 1
        running.runID = "run-1"
        running.updatedAt = Timestamp(Date(timeIntervalSince1970: 1_700_003_100))
        try await store.upsertWorkTicket(running)
        let afterTransition = try await store.workTickets()
        XCTAssertEqual(afterTransition.count, 2, "upserting an existing ticket must update in place, not insert a third row")
        let updated = afterTransition.first { $0.id == first.id }
        XCTAssertEqual(updated?.state, .running)
        XCTAssertEqual(updated?.attemptCount, 1)
        XCTAssertEqual(updated?.runID, "run-1")
        XCTAssertFalse(updated?.state.isTerminal ?? true)

        var succeeded = running
        succeeded.state = .succeeded
        try await store.upsertWorkTicket(succeeded)
        let afterCompletion = try await store.workTickets()
        XCTAssertEqual(afterCompletion.first { $0.id == first.id }?.state, .succeeded)
        XCTAssertTrue(WorkTicketState.succeeded.isTerminal)
        XCTAssertTrue(WorkTicketState.failed.isTerminal)
        XCTAssertTrue(WorkTicketState.cancelled.isTerminal)
        XCTAssertFalse(WorkTicketState.pending.isTerminal)
        XCTAssertFalse(WorkTicketState.deferred.isTerminal)
    }

    func testTargetedWorkTicketQueriesReturnOnlyMatchingRowsWithLargeHistory() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let now = Timestamp(Date(timeIntervalSince1970: 1_700_003_500))
        let context = ModelContext(store.container)
        for index in 0..<1_000 {
            let ticket = WorkTicket(kind: .articlePreparation, subjectID: "settled-\(index)",
                requestSequence: index + 1, state: .succeeded, requestedAt: now, updatedAt: now)
            context.insert(LocalLibrarySchemaV22Models.WorkTicketRecord(ticket))
        }
        let current = WorkTicket(kind: .podcastPreparation, subjectID: "current-subject",
            requestSequence: 1_001, state: .pending, requestedAt: now, updatedAt: now)
        context.insert(LocalLibrarySchemaV22Models.WorkTicketRecord(current))
        try context.save()

        let beforeExact = await store.targetedWorkTicketRowsRead
        let found = try await store.workTicket(kind: .podcastPreparation, subjectID: "current-subject")
        XCTAssertEqual(found, Optional(current))
        let exactRows = await store.targetedWorkTicketRowsRead
        XCTAssertEqual(exactRows - beforeExact, 1)

        let beforeMissing = await store.targetedWorkTicketRowsRead
        let missing = try await store.workTicket(kind: .podcastDownload, subjectID: "absent-subject")
        XCTAssertNil(missing)
        let missingRows = await store.targetedWorkTicketRowsRead
        XCTAssertEqual(missingRows - beforeMissing, 0)

        let beforeExists = await store.targetedWorkTicketRowsRead
        let hasPending = try await store.hasNonTerminalWorkTickets()
        XCTAssertTrue(hasPending)
        let activeRows = await store.targetedWorkTicketRowsRead
        XCTAssertEqual(activeRows - beforeExists, 1)

        var settled = try XCTUnwrap(found)
        settled.state = .succeeded
        _ = try await store.upsertWorkTicket(settled)
        let beforeEmptyExists = await store.targetedWorkTicketRowsRead
        let hasWaitingWork = try await store.hasNonTerminalWorkTickets()
        XCTAssertFalse(hasWaitingWork)
        let noActiveRows = await store.targetedWorkTicketRowsRead
        XCTAssertEqual(noActiveRows - beforeEmptyExists, 0)
    }

    /// A retry is a new request, but not a second durable row. Its newer
    /// sequence atomically replaces the old terminal attempt, so an old
    /// completion that lands late cannot reopen or overwrite the retry.
    func testReadmittingATerminalTicketReplacesPolicyAndRejectsLateOlderWrites() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let firstAt = Timestamp(Date(timeIntervalSince1970: 1_700_005_000))
        let retryAt = Timestamp(Date(timeIntervalSince1970: 1_700_005_100))
        let oldSnapshot = Data("removeAds=false".utf8)
        let newSnapshot = Data("removeAds=true".utf8)
        let oldProcessing = Data("offPeak".utf8)
        let newProcessing = Data("immediate".utf8)

        _ = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "episode-retry", requestSequence: 10,
            policySnapshot: oldSnapshot, processingPolicy: oldProcessing, to: .running, at: firstAt
        )
        _ = try await store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: "episode-retry", requestSequence: 10,
            to: .failed, failureKind: "retryable", lastFailureMessage: "old failure", at: firstAt
        )
        let failedTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: "episode-retry")
        var failed = try XCTUnwrap(failedTicket)
        failed.runID = "old-run"
        failed.nextEligibleAt = Timestamp(firstAt.date.addingTimeInterval(60))
        failed.resolvedItemID = "old-resolution"
        try await store.upsertWorkTicket(failed)

        let retried = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "episode-retry", requestSequence: 11,
            policySnapshot: newSnapshot, processingPolicy: newProcessing, to: .running, at: retryAt
        )
        XCTAssertEqual(retried.requestSequence, 11)
        XCTAssertEqual(retried.state, .running)
        XCTAssertEqual(retried.attemptCount, 1, "a newer request starts at zero and entered running once")
        XCTAssertEqual(retried.policySnapshot, newSnapshot)
        XCTAssertEqual(retried.processingPolicy, newProcessing)
        XCTAssertNil(retried.failureKind)
        XCTAssertNil(retried.lastFailureMessage)
        XCTAssertNil(retried.nextEligibleAt)
        XCTAssertNil(retried.runID)
        XCTAssertNil(retried.resolvedItemID)

        let duplicateRunning = try await store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: "episode-retry", requestSequence: 11,
            to: .running, at: retryAt
        )
        XCTAssertEqual(duplicateRunning.attemptCount, 1, "a duplicate running write is not another attempt")

        let lateOlderFailure = try await store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: "episode-retry", requestSequence: 10,
            to: .failed, failureKind: "terminal", lastFailureMessage: "late old failure", at: retryAt
        )
        XCTAssertEqual(lateOlderFailure, duplicateRunning, "a late older attempt is a no-op")
        let tickets = try await store.workTickets().filter { $0.id == retried.id }
        XCTAssertEqual(tickets, [duplicateRunning], "re-admission retains exactly one row per ticket key")
    }

    /// REQUIRED EMPIRICAL CHECK: establishes what this repo's SwiftData
    /// version actually does when a main-actor write and a store-actor write
    /// race a conflicting insert against `WorkTicketRecord.id`'s
    /// `@Attribute(.unique)`. `issueWorkTicket`'s find-or-insert pattern is
    /// only safe if one write wins deterministically (either by throwing or
    /// by the constraint rejecting/merging the loser) -- silent duplication
    /// would mean two live tickets for the same subject, which later steps
    /// must not build on.
    func testConcurrentUniqueInsertAcrossStoreActorAndMainActorContexts() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let requestedAt = Timestamp(Date(timeIntervalSince1970: 1_700_004_000))

        async let storeActorWrite: WorkTicket = store.issueWorkTicket(
            kind: .podcastDownload, subjectID: "race-subject", requestedAt: requestedAt
        )
        async let mainActorWrite: Void = MainActor.run {
            try store.seedRawWorkTicket(
                kind: .podcastDownload, subjectID: "race-subject", requestSequence: 999, requestedAt: requestedAt
            )
        }

        var storeActorError: Error?
        var mainActorError: Error?
        do { _ = try await storeActorWrite } catch { storeActorError = error }
        do { _ = try await mainActorWrite } catch { mainActorError = error }

        let tickets = try await store.workTickets()
        let matching = tickets.filter { $0.kind == .podcastDownload && $0.subjectID == "race-subject" }

        // This assertion IS the empirical finding: it records, via the
        // failure message if it fails, exactly what this SwiftData version
        // did with the race. See HISTORY.md / the task report for the
        // observed outcome; do not "fix" this test to force it green without
        // updating that report.
        XCTAssertEqual(matching.count, 1,
            "expected exactly one surviving row for a raced unique insert, found \(matching.count) " +
            "(storeActorError=\(String(describing: storeActorError)), mainActorError=\(String(describing: mainActorError)))")
    }

    /// Step 3 done-condition: a second `reconcileWorkTickets` pass must be a
    /// no-op. A run where the second call has nothing left to import, adopt,
    /// or close would pass trivially and prove nothing about the
    /// find-or-insert paths reconciliation depends on, so this seeds a
    /// still-pending ticket, a running ticket belonging to a dead process,
    /// and a retryable orphan download *before either call*, then compares
    /// a full sorted snapshot of every column across both passes.
    func testReconcilingWorkTicketsASecondTimeChangesNothing() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let feedURL = URL(string: "https://podcasts.example.test/reconcile/feed.xml")!
        let (feed, all) = try episodes(feedURL: feedURL, origin: origin, daysAgo: [1, 2])
        let store = try LocalLibraryStore(url: url)
        try await store.save(feed: feed)
        try await store.save(subscription: PodcastSubscription(feedID: feed.itemID, subscribedAt: Timestamp(origin)))
        _ = try await store.admitPodcastEpisodes(all, admission: .incremental, claimingNewest: 2)

        // An orphan retryable download with no ticket yet -- step 2 should adopt it once.
        let retryableEpisode = all[0].itemID
        try await store.save(download: PodcastDownload(
            episodeID: retryableEpisode, status: .failed, updatedAt: Timestamp(origin), failureKind: .retryable
        ))

        let requestedAt = Timestamp(origin)
        // A ticket already in the queue that neither step should touch.
        let untouched = try await store.issueWorkTicket(
            kind: .articlePreparation, subjectID: "article-untouched", requestedAt: requestedAt
        )

        // A running ticket this process did not start -- step 3 should close it.
        var running = try await store.issueWorkTicket(
            kind: .podcastPreparation, subjectID: "episode-running", requestedAt: requestedAt
        )
        running.state = .running
        running.attemptCount = 1
        running.runID = "dead-run"
        running.updatedAt = requestedAt
        try await store.upsertWorkTicket(running)

        let deferral = WorkTicketImportedDeferral(
            subjectID: "episode-deferred",
            policySnapshot: Data("snapshot".utf8), processingPolicy: Data("policy".utf8)
        )

        let firstNow = Timestamp(origin.addingTimeInterval(3_600))
        let first = try await store.reconcileWorkTickets(
            now: firstNow, sequenceFloor: 0, importedDeferrals: [deferral]
        )
        XCTAssertEqual(first.importedDeferralCount, 1)
        XCTAssertEqual(first.adoptedDownloadCount, 1)
        XCTAssertEqual(first.closedRunCount, 1)
        XCTAssertEqual(first.prunedCount, 0)

        let firstSnapshot = try await store.workTickets().sorted { $0.id < $1.id }
        XCTAssertTrue(firstSnapshot.contains { $0.id == untouched.id && $0.state == .pending },
                      "the pre-existing pending ticket must be left alone")
        XCTAssertTrue(firstSnapshot.contains { $0.id == running.id && $0.state == .pending && $0.attemptCount == 1 },
                      "the interrupted preparation retries: pending, its one admitted run still counted once")

        let secondNow = Timestamp(origin.addingTimeInterval(3_660))
        let second = try await store.reconcileWorkTickets(
            now: secondNow, sequenceFloor: 0, importedDeferrals: [deferral]
        )
        XCTAssertEqual(second.importedDeferralCount, 0, "the deferral already has a ticket")
        XCTAssertEqual(second.adoptedDownloadCount, 0, "the download already has a ticket")
        XCTAssertEqual(second.closedRunCount, 0, "nothing is running any more")
        XCTAssertEqual(second.prunedCount, 0)

        let secondSnapshot = try await store.workTickets().sorted { $0.id < $1.id }
        XCTAssertEqual(firstSnapshot, secondSnapshot, "a second reconcile must change nothing")
    }

    func testReconcileWorkTicketsReportsCountedProgress() async throws {
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: [LocalLibraryStore.WorkTicketReconciliationProgress] = []

            func append(_ update: LocalLibraryStore.WorkTicketReconciliationProgress) {
                lock.withLock { stored.append(update) }
            }

            var updates: [LocalLibraryStore.WorkTicketReconciliationProgress] {
                lock.withLock { stored }
            }
        }

        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let now = Timestamp(Date(timeIntervalSince1970: 1_700_010_000))
        let recorder = ProgressRecorder()

        let result = try await store.reconcileWorkTickets(
            now: now, sequenceFloor: 0,
            importedDeferrals: [
                WorkTicketImportedDeferral(subjectID: "first"),
                WorkTicketImportedDeferral(subjectID: "second"),
            ],
            progress: { recorder.append($0) }
        )
        let progress = recorder.updates

        XCTAssertEqual(
            progress.filter { $0.step == .importingDeferrals }.map { "\($0.done)/\($0.total)" },
            ["0/2", "1/2", "2/2"]
        )
        XCTAssertEqual(result.importedDeferralCount, 2)
        XCTAssertTrue(result.errors.isEmpty)
        let firstTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: "first")
        let secondTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: "second")
        XCTAssertNotNil(firstTicket)
        XCTAssertNotNil(secondTicket)
        XCTAssertEqual(
            Set(progress.filter { $0.step != .importingDeferrals }.map(\.step)),
            Set(LocalLibraryStore.WorkTicketReconciliationStep.allCases.filter { $0 != .importingDeferrals }),
            "every recovery step reports even when it has no candidate tickets"
        )
    }

    func testQuitInterruptedDownloadCountsStartsAndStopsAfterThreeAttempts() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let id = try ItemID(rawValue: "item-" + String(repeating: "e", count: 64))
        let now = Timestamp(Date())
        var ticket = try await store.applyWorkTicketTransition(
            kind: .podcastDownload, subjectID: id.rawValue, to: .running, at: now
        )
        for attempt in 1...3 {
            try await store.save(download: try PodcastDownload(
                episodeID: id, status: .downloading, bytesReceived: Int64(attempt * 100), updatedAt: now
            ))
            XCTAssertEqual(ticket.attemptCount, attempt)
            let interrupted = try await store.interruptPodcastDownloadForTermination(
                subjectID: id.rawValue, requestSequence: ticket.requestSequence,
                attemptCount: ticket.attemptCount, at: now
            )
            XCTAssertEqual(interrupted?.attemptCount, attempt)
            XCTAssertEqual(interrupted?.state, attempt < 3 ? .pending : .failed)
            XCTAssertEqual(interrupted?.failureKind, WorkTicketFailure.interrupted.rawValue)
            let repeated = try await store.interruptPodcastDownloadForTermination(
                subjectID: id.rawValue, requestSequence: ticket.requestSequence,
                attemptCount: ticket.attemptCount, at: now
            )
            XCTAssertNil(repeated, "an already settled attempt cannot interrupt twice")
            _ = try await store.reconcileWorkTickets(now: now, sequenceFloor: 0, importedDeferrals: [])
            let reconciled = try await store.workTicket(kind: .podcastDownload, subjectID: id.rawValue)
            XCTAssertEqual(reconciled, interrupted, "pending recovery spends no attempt")
            let next = try await store.beginInterruptedPodcastDownloadAttempt(
                subjectID: id.rawValue, requestSequence: ticket.requestSequence,
                attemptCount: attempt, at: now
            )
            if attempt < 3 { ticket = try XCTUnwrap(next) }
            else {
                XCTAssertNil(next, "there is no fourth automatic transfer")
                let before = try await store.download(for: id)
                let forced = try await store.beginInterruptedPodcastDownloadAttempt(
                    subjectID: id.rawValue, requestSequence: ticket.requestSequence,
                    attemptCount: attempt, claimingDownload: true, at: now
                )
                XCTAssertNil(forced)
                let after = try await store.download(for: id)
                XCTAssertEqual(after, before, "exhausted automatic recovery cannot take a fresh claim")
            }
        }
        let download = try await store.download(for: id)
        XCTAssertEqual(download?.status, .failed)
        XCTAssertEqual(download?.failureKind, .terminal)
        XCTAssertEqual(download?.bytesReceived, 300)
        let resumable = try await store.resumablePodcastDownloads()
        XCTAssertTrue(resumable.isEmpty)
    }

    func testQuitInterruptionRejectsStaleRequestAndAttemptOwnership() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let now = Timestamp(Date())
        let original = try await store.applyWorkTicketTransition(
            kind: .podcastDownload, subjectID: "owned", to: .running, at: now
        )
        _ = try await store.interruptPodcastDownloadForTermination(
            subjectID: "owned", requestSequence: original.requestSequence, attemptCount: 1, at: now
        )
        let replay = try await store.beginInterruptedPodcastDownloadAttempt(
            subjectID: "owned", requestSequence: original.requestSequence, attemptCount: 1, at: now
        )
        let lateAttempt = try await store.interruptPodcastDownloadForTermination(
            subjectID: "owned", requestSequence: original.requestSequence, attemptCount: 1, at: now
        )
        XCTAssertNil(lateAttempt)
        let afterLateAttempt = try await store.workTicket(kind: .podcastDownload, subjectID: "owned")
        XCTAssertEqual(afterLateAttempt, replay)
        let newer = try await store.readmitWorkTicket(
            kind: .podcastDownload, subjectID: "owned", requestSequence: original.requestSequence + 1,
            to: .running, at: now
        )
        let lateRequest = try await store.interruptPodcastDownloadForTermination(
            subjectID: "owned", requestSequence: original.requestSequence, attemptCount: 2, at: now
        )
        XCTAssertNil(lateRequest)
        let afterLateRequest = try await store.workTicket(kind: .podcastDownload, subjectID: "owned")
        XCTAssertEqual(afterLateRequest, newer)
    }

    func testQuitInterruptionPreservesCompletedTransferAndCancelledTicket() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let id = try ItemID(rawValue: "item-" + String(repeating: "f", count: 64))
        let now = Timestamp(Date())
        let ticket = try await store.applyWorkTicketTransition(
            kind: .podcastDownload, subjectID: id.rawValue, to: .running, at: now
        )
        let completed = try PodcastDownload(
            episodeID: id, status: .completed, bytesReceived: 200,
            localURL: url.deletingLastPathComponent().appendingPathComponent("complete.mp3"),
            contentHash: "sha256:" + String(repeating: "f", count: 64), updatedAt: now
        )
        try await store.save(download: completed)
        let settled = try await store.interruptPodcastDownloadForTermination(
            subjectID: id.rawValue, requestSequence: ticket.requestSequence, attemptCount: 1, at: now
        )
        XCTAssertEqual(settled?.state, .succeeded)
        let after = try await store.download(for: id)
        XCTAssertEqual(after, completed)
        let cancelled = try await store.applyWorkTicketTransition(
            kind: .podcastDownload, subjectID: "cancelled", to: .cancelled, at: now
        )
        let interrupted = try await store.interruptPodcastDownloadForTermination(
            subjectID: "cancelled", requestSequence: cancelled.requestSequence, attemptCount: 0, at: now
        )
        let replay = try await store.beginInterruptedPodcastDownloadAttempt(
            subjectID: "cancelled", requestSequence: cancelled.requestSequence, attemptCount: 0, at: now
        )
        XCTAssertNil(interrupted)
        XCTAssertNil(replay)
        let afterCancel = try await store.workTicket(kind: .podcastDownload, subjectID: "cancelled")
        XCTAssertEqual(afterCancel, cancelled)

        // A deliberate new request must receive a fresh interruption budget,
        // even when the previous completed request used all three starts.
        var previous = try XCTUnwrap(settled)
        previous.attemptCount = 3
        previous.failureKind = WorkTicketFailure.interrupted.rawValue
        try await store.upsertWorkTicket(previous)
        let manual = try await store.beginManualInterruptedPodcastDownload(
            subjectID: id.rawValue, requestSequence: previous.requestSequence,
            attemptCount: 3, at: now
        )
        let first = try XCTUnwrap(manual)
        XCTAssertGreaterThan(first.requestSequence, previous.requestSequence)
        XCTAssertEqual(first.attemptCount, 1)
        XCTAssertNil(first.failureKind)
        let interruptedManual = try await store.interruptPodcastDownloadForTermination(
            subjectID: id.rawValue, requestSequence: first.requestSequence, attemptCount: 1, at: now
        )
        XCTAssertEqual(interruptedManual?.state, .pending)
        XCTAssertEqual(interruptedManual?.attemptCount, 1)
        let latePrevious = try await store.interruptPodcastDownloadForTermination(
            subjectID: id.rawValue, requestSequence: previous.requestSequence, attemptCount: 3, at: now
        )
        XCTAssertNil(latePrevious)
        let current = try await store.workTicket(kind: .podcastDownload, subjectID: id.rawValue)
        XCTAssertEqual(current, interruptedManual)
    }

    // MARK: - V13 episode removals

    /// Task 4.5 done-condition 2: a V12 store seeded with a bare `retiredAt`
    /// row and two standalone dismissal tombstones -- one whose episode row
    /// still exists, one whose row is already gone, the ordinary case since
    /// dismissal used to delete it -- reconciles so every removal becomes a
    /// `removalKind` on an episode row, nothing lost or duplicated, and a
    /// second run changes nothing further.
    func testReconcileEpisodeRemovalsFoldsPreV13RemovalsOntoTheEpisodeRow() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let origin = Date(timeIntervalSince1970: 1_700_004_000)
        let feedURL = URL(string: "https://podcasts.example.test/v13-removals/feed.xml")!
        let (_, all) = try episodes(feedURL: feedURL, origin: origin, daysAgo: [1, 2])
        let retiredEpisode = all[0]
        let dismissedWithSurvivingRow = all[1]
        let goneEnclosure = URL(string: "https://podcasts.example.test/v13-removals/gone.mp3")!
        let goneEpisodeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "gone", enclosureURL: goneEnclosure
        )

        try LocalLibraryStore.createV12MigrationFixture(
            at: url, episodes: [retiredEpisode, dismissedWithSurvivingRow],
            retiredEpisodeIDs: [retiredEpisode.itemID.rawValue],
            dismissals: [
                (episodeID: dismissedWithSurvivingRow.itemID.rawValue, feedID: dismissedWithSurvivingRow.feedID.rawValue,
                 title: dismissedWithSurvivingRow.title, dismissedAt: origin.addingTimeInterval(100)),
                (episodeID: goneEpisodeID.rawValue, feedID: nil, title: "Gone episode",
                 dismissedAt: origin.addingTimeInterval(200)),
            ]
        )

        let migrated = try LocalLibraryStore(url: url)
        let inspection = try await migrated.inspect()
        XCTAssertEqual(inspection.schemaVersion, .current, "the migration plan must carry a V12 store to the current schema")

        let first = try await migrated.reconcileEpisodeRemovals()
        XCTAssertEqual(first.backfilledRetirementCount, 1)
        XCTAssertEqual(first.convertedDismissalCount, 2)

        var retiredKind = try await migrated.removalKind(for: retiredEpisode.itemID)
        var dismissedKind = try await migrated.removalKind(for: dismissedWithSurvivingRow.itemID)
        var goneKind = try await migrated.removalKind(for: goneEpisodeID)
        XCTAssertEqual(retiredKind, .retired)
        XCTAssertEqual(dismissedKind, .dismissed)
        XCTAssertEqual(goneKind, .dismissed,
                       "a tombstone whose row was already gone gets a placeholder row, not silent loss")

        let dismissed = try await migrated.dismissedPodcastEpisodes().map(\.episodeID).sorted { $0.rawValue < $1.rawValue }
        XCTAssertEqual(dismissed, [dismissedWithSurvivingRow.itemID, goneEpisodeID].sorted { $0.rawValue < $1.rawValue })

        let second = try await migrated.reconcileEpisodeRemovals()
        XCTAssertEqual(second.backfilledRetirementCount, 0, "a second run finds nothing left to backfill")
        XCTAssertEqual(second.convertedDismissalCount, 0, "the tombstones are gone after the first run")
        retiredKind = try await migrated.removalKind(for: retiredEpisode.itemID)
        dismissedKind = try await migrated.removalKind(for: dismissedWithSurvivingRow.itemID)
        goneKind = try await migrated.removalKind(for: goneEpisodeID)
        XCTAssertEqual(retiredKind, .retired)
        XCTAssertEqual(dismissedKind, .dismissed)
        XCTAssertEqual(goneKind, .dismissed)
    }

    /// A retired episode and a dismissed one both come back through the same
    /// store operation.
    func testRestoreEpisodeReversesBothRetirementAndDismissalThroughOneOperation() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let origin = Date(timeIntervalSince1970: 1_700_005_000)
        let feedURL = URL(string: "https://podcasts.example.test/v13-restore/feed.xml")!
        let (feed, all) = try episodes(feedURL: feedURL, origin: origin, daysAgo: [1, 2])
        let retiredEpisode = all[0]
        let dismissedEpisode = all[1]
        let store = try LocalLibraryStore(url: url)
        try await store.save(feed: feed)
        try await store.save(subscription: PodcastSubscription(feedID: feed.itemID, subscribedAt: Timestamp(origin)))
        try await store.savePodcastEpisodes(all, admission: .backfill)
        _ = try await store.retireEpisode(retiredEpisode.itemID, at: Timestamp(origin))
        try await store.dismissPodcastEpisode(dismissedEpisode.itemID, at: Timestamp(origin))

        let restoredRetired = try await store.restoreEpisode(retiredEpisode.itemID)
        let restoredDismissed = try await store.restoreEpisode(dismissedEpisode.itemID)
        XCTAssertTrue(restoredRetired)
        XCTAssertTrue(restoredDismissed)

        let retiredKindAfter = try await store.removalKind(for: retiredEpisode.itemID)
        let dismissedKindAfter = try await store.removalKind(for: dismissedEpisode.itemID)
        let retiredAtAfterRetired = try await store.retiredAt(for: retiredEpisode.itemID)
        let retiredAtAfterDismissed = try await store.retiredAt(for: dismissedEpisode.itemID)
        XCTAssertNil(retiredKindAfter)
        XCTAssertNil(dismissedKindAfter)
        XCTAssertNil(retiredAtAfterRetired)
        XCTAssertNil(retiredAtAfterDismissed)
    }
}

extension LocalLibraryStoreTests {
    // MARK: - V22 running-ticket deferral

    private func deferralTime(_ offset: TimeInterval) -> Timestamp {
        Timestamp(Date(timeIntervalSince1970: 1_700_009_000 + offset))
    }

    /// A deferral keeps the request's place and identity; only a resume
    /// spends an attempt, and a newer request starts its own deferral record.
    func testDeferRunningWorkTicketKeepsRequestIdentityAndCountsDeferrals() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let policy = Data("admitted-policy".utf8)
        _ = try await store.readmitWorkTicket(kind: .podcastPreparation, subjectID: "ep", requestSequence: 5,
            policySnapshot: policy, to: .pending, at: deferralTime(0))
        let running = try await store.applyWorkTicketTransition(kind: .podcastPreparation, subjectID: "ep",
            requestSequence: 5, to: .running, at: deferralTime(10))
        XCTAssertEqual(running.attemptCount, 1)

        let first = try await store.deferRunningWorkTicket(subjectID: "ep", requestSequence: 5, attemptCount: 1,
            until: deferralTime(130), reason: .providerRateLimited, at: deferralTime(20))
        let deferred = try XCTUnwrap(first)
        XCTAssertEqual(deferred.state, .deferred)
        XCTAssertEqual(deferred.nextEligibleAt, deferralTime(130))
        XCTAssertEqual(deferred.requestedAt, deferralTime(0), "intake time is the request's, not the deferral's")
        XCTAssertEqual(deferred.requestSequence, 5)
        XCTAssertEqual(deferred.attemptCount, 1, "a deferral spends no attempt")
        XCTAssertEqual(deferred.policySnapshot, policy)
        XCTAssertEqual(deferred.failureKind, WorkTicketDeferralReason.providerRateLimited.rawValue)
        XCTAssertEqual(deferred.firstDeferredAt, deferralTime(20))
        XCTAssertEqual(deferred.deferralCount, 1)
        let persisted = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(persisted, deferred)

        // The resume goes through the ordinary admission write, which opens a
        // new generation by spending one attempt.
        let resumed = try await store.readmitWorkTicket(kind: .podcastPreparation, subjectID: "ep",
            requestSequence: 5, to: .running, at: deferralTime(130))
        XCTAssertEqual(resumed.attemptCount, 2)
        XCTAssertEqual(resumed.firstDeferredAt, deferralTime(20))
        let second = try await store.deferRunningWorkTicket(subjectID: "ep", requestSequence: 5, attemptCount: 2,
            until: deferralTime(430), reason: .providerUnavailable, at: deferralTime(140))
        XCTAssertEqual(second?.attemptCount, 2)
        XCTAssertEqual(second?.requestedAt, deferralTime(0))
        XCTAssertEqual(second?.firstDeferredAt, deferralTime(20), "the wait is measured from the first deferral")
        XCTAssertEqual(second?.deferralCount, 2)
        XCTAssertEqual(second?.nextEligibleAt, deferralTime(430))

        let newer = try await store.readmitWorkTicket(kind: .podcastPreparation, subjectID: "ep",
            requestSequence: 6, to: .pending, at: deferralTime(200))
        XCTAssertNil(newer.firstDeferredAt)
        XCTAssertNil(newer.deferralCount)
        XCTAssertNil(newer.nextEligibleAt)
    }

    /// Only the owner of the running generation may park it, and every other
    /// writer keeps the forward-only rule.
    func testDeferRunningWorkTicketRefusesStaleWritersAndOtherWritersStayForwardOnly() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let running = try await store.readmitWorkTicket(kind: .podcastPreparation, subjectID: "ep",
            requestSequence: 5, to: .running, at: deferralTime(0))
        for (sequence, attempt) in [(4, 1), (6, 1), (5, 0), (5, 2)] {
            let refused = try await store.deferRunningWorkTicket(subjectID: "ep", requestSequence: sequence,
                attemptCount: attempt, until: deferralTime(600), reason: .dailyRequestCap, at: deferralTime(5))
            XCTAssertNil(refused, "sequence \(sequence) attempt \(attempt) is not the running generation")
        }
        let missing = try await store.deferRunningWorkTicket(subjectID: "other", requestSequence: 5, attemptCount: 1,
            until: deferralTime(600), reason: .dailyRequestCap, at: deferralTime(5))
        XCTAssertNil(missing)
        _ = try await store.readmitWorkTicket(kind: .podcastDownload, subjectID: "dl", requestSequence: 7,
            to: .running, at: deferralTime(0))
        let download = try await store.deferRunningWorkTicket(subjectID: "dl", requestSequence: 7, attemptCount: 1,
            until: deferralTime(600), reason: .dailyRequestCap, at: deferralTime(5))
        XCTAssertNil(download, "only preparation tickets are deferred")
        let unchanged = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(unchanged, running, "a refused deferral writes nothing, not even updatedAt")

        // A late admission write still cannot drag a running ticket backward.
        for late in [WorkTicketState.pending, .deferred] {
            do {
                _ = try await store.applyWorkTicketTransition(kind: .podcastPreparation, subjectID: "ep",
                    requestSequence: 5, to: late, at: deferralTime(6))
                XCTFail("\(late) over running must be refused")
            } catch LocalLibraryStoreError.invalidWorkTicketTransition {}
        }
        XCTAssertFalse(WorkTicketState.running.canTransition(to: .deferred))
        XCTAssertFalse(WorkTicketState.running.canTransition(to: .pending))
        let afterLate = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(afterLate, running)

        let deferred = try await store.deferRunningWorkTicket(subjectID: "ep", requestSequence: 5, attemptCount: 1,
            until: deferralTime(600), reason: .providerUsageLimit, at: deferralTime(7))
        XCTAssertNotNil(deferred)
        let again = try await store.deferRunningWorkTicket(subjectID: "ep", requestSequence: 5, attemptCount: 1,
            until: deferralTime(900), reason: .providerUsageLimit, at: deferralTime(8))
        XCTAssertNil(again, "a ticket no longer running cannot be deferred again")
        let attempt = try PreparationAttemptIdentity(requestSequence: 5, attemptCount: 1)
        let finished = try await store.finishPreparationAttempt(subjectID: "ep", attempt: attempt,
            state: .succeeded, at: deferralTime(9))
        XCTAssertNil(finished, "the parked generation's late terminal write is fenced off")
        let afterFinish = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(afterFinish, deferred)
    }

    /// W-INV-036: across a relaunch a deferred generation stays open and
    /// deferred with its time; its resume makes it a superseded generation.
    func testDeferredGenerationSurvivesReconciliationAndRestartClosure() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        let (_, episode) = try podcastValues()
        let subjectID = episode.itemID.rawValue
        let running = try await store.readmitWorkTicket(kind: .podcastPreparation, subjectID: subjectID,
            requestSequence: 3, to: .running, at: deferralTime(0))
        let attempt = try PreparationAttemptIdentity(requestSequence: 3, attemptCount: running.attemptCount)
        let requestID = PodcastPreparationPipeline.requestID(for: episode.itemID)
        let active = try PreparationStatus(stage: .extracting, detail: "labelling", cancellable: true,
            emittedAt: deferralTime(1), attempt: attempt)
        try await store.record(preparation: .init(id: requestID + "|" + attempt.key + "|extracting#1",
            itemID: episode.itemID, requestID: requestID, status: active))
        let deferred = try await store.deferRunningWorkTicket(subjectID: subjectID, requestSequence: 3,
            attemptCount: attempt.attemptCount, until: deferralTime(3_600), reason: .providerRateLimited,
            at: deferralTime(2))

        let reconciliation = try await store.reconcileWorkTickets(now: deferralTime(60), sequenceFloor: 0,
            importedDeferrals: [])
        XCTAssertEqual(reconciliation.closedRunCount, 0)
        let afterReconcile = try await store.workTicket(kind: .podcastPreparation, subjectID: subjectID)
        XCTAssertEqual(afterReconcile, deferred, "deferred, same time, same attempt")
        let runsBefore = try await store.preparationRuns()
        let run = try XCTUnwrap(runsBefore.first)
        let closed = try await store.closeInactivePreparationRun(run, at: deferralTime(60), detail: "Interrupted")
        XCTAssertFalse(closed, "a waiting generation is not an interrupted one")
        let runsAfter = try await store.preparationRuns()
        XCTAssertFalse(try XCTUnwrap(runsAfter.first).isTerminal)
        let status = try await store.currentPreparationStatuses(for: [episode.itemID])[episode.itemID]
        XCTAssertEqual(status?.state, .deferred)
        XCTAssertEqual(status?.attemptCount, attempt.attemptCount)

        _ = try await store.readmitWorkTicket(kind: .podcastPreparation, subjectID: subjectID,
            requestSequence: 3, to: .running, at: deferralTime(3_600))
        let superseded = try await store.closeInactivePreparationRun(run, at: deferralTime(3_601), detail: "Interrupted")
        XCTAssertTrue(superseded, "once resumed, the parked generation is superseded and closes append-only")
    }

    /// A resume spends an attempt, so a ticket that waited three times is on
    /// attempt 4. Quitting mid-run must return it to pending, not fail it:
    /// the three waits do not count toward the worker-attempt bound.
    func testInterruptedRunAfterDeferralsIsNotClosedAsExhausted() async throws {
        let url = makeURL(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(url: url)
        for attempt in 1...4 {
            let running = try await store.readmitWorkTicket(kind: .podcastPreparation, subjectID: "ep",
                requestSequence: 5, to: .running, at: deferralTime(Double(attempt * 100)))
            XCTAssertEqual(running.attemptCount, attempt)
            guard attempt < 4 else { break }
            let deferred = try await store.deferRunningWorkTicket(subjectID: "ep", requestSequence: 5,
                attemptCount: attempt, until: deferralTime(Double(attempt * 100 + 50)),
                reason: .providerUnavailable, at: deferralTime(Double(attempt * 100 + 1)))
            XCTAssertEqual(deferred?.deferralCount, attempt)
        }
        _ = try await store.reconcileWorkTickets(now: deferralTime(500), sequenceFloor: 0, importedDeferrals: [])
        let interrupted = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(interrupted?.state, .pending, "three waits and one interrupted run are not four failures")
        XCTAssertEqual(interrupted?.attemptCount, 4, "closing an interrupted run adds no second attempt")
        XCTAssertEqual(interrupted?.deferralCount, 3)
        XCTAssertEqual(interrupted?.firstDeferredAt, deferralTime(101))
    }
}
