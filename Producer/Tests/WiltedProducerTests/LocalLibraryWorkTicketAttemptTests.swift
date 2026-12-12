import Foundation
import XCTest
import WiltedDomain
@testable import WiltedProducer

/// An admitted preparation run is charged exactly one attempt: queueing,
/// relaunch recovery and a newer request do not add or inherit others.
final class LocalLibraryWorkTicketAttemptTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_700_000_000)

    private func at(_ seconds: TimeInterval) -> Timestamp { Timestamp(origin.addingTimeInterval(seconds)) }

    private func makeStore() throws -> (LocalLibraryStore, URL) {
        let url = OwnedTestTemp.root
            .appendingPathComponent("wilted-attempt-\(UUID().uuidString)")
            .appendingPathComponent("library.sqlite")
        return (try LocalLibraryStore(url: url), url)
    }

    func testQueuedRequestIsPendingWithNoAttemptAndKeepsItsPolicyAcrossRelaunch() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let policy = Data("frozen-policy".utf8)
        let queued = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 7,
            policySnapshot: policy, to: .pending, at: at(0))
        XCTAssertEqual(queued.state, .pending)
        XCTAssertEqual(queued.attemptCount, 0)

        // A second pending write for the same request, as a relaunched run makes, is a no-op.
        let rewritten = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 7,
            policySnapshot: Data("other".utf8), to: .pending, at: at(5))
        XCTAssertEqual(rewritten.attemptCount, 0)
        XCTAssertEqual(rewritten.policySnapshot, policy, "the frozen policy never changes inside one request")

        _ = try await store.reconcileWorkTickets(now: at(60), sequenceFloor: 0, importedDeferrals: [])
        let relaunched = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(relaunched?.state, .pending)
        XCTAssertEqual(relaunched?.attemptCount, 0)
        XCTAssertEqual(relaunched?.policySnapshot, policy)
        XCTAssertEqual(relaunched?.requestSequence, 7)
    }

    func testOneAdmittedRunThenInterruptionIsOneAttempt() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for kind in [WorkTicketKind.podcastPreparation, .articlePreparation] {
            _ = try await store.readmitWorkTicket(
                kind: kind, subjectID: "s", requestSequence: 3, to: .pending, at: at(0))
            let running = try await store.readmitWorkTicket(
                kind: kind, subjectID: "s", requestSequence: 3, to: .running, at: at(1))
            XCTAssertEqual(running.attemptCount, 1)

            let closed = try await store.reconcileWorkTickets(now: at(30), sequenceFloor: 0, importedDeferrals: [])
            XCTAssertEqual(closed.closedRunCount, 1)
            let ticket = try await store.workTicket(kind: kind, subjectID: "s")
            XCTAssertEqual(ticket?.state, .pending, "\(kind)")
            XCTAssertEqual(ticket?.attemptCount, 1, "closing an interrupted run adds no attempt (\(kind))")
        }
    }

    func testThirdInterruptedWorkerAttemptFailsTheTicket() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(WorkTicket.maximumPreparationWorkerAttempts, 3)
        _ = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 9, to: .pending, at: at(0))
        for attempt in 1...3 {
            let running = try await store.readmitWorkTicket(
                kind: .podcastPreparation, subjectID: "ep", requestSequence: 9, to: .running, at: at(Double(attempt * 10)))
            XCTAssertEqual(running.attemptCount, attempt)
            _ = try await store.reconcileWorkTickets(
                now: at(Double(attempt * 10 + 5)), sequenceFloor: 0, importedDeferrals: [])
            let closed = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
            XCTAssertEqual(closed?.attemptCount, attempt)
            if attempt < 3 {
                XCTAssertEqual(closed?.state, .pending, "interrupted attempt \(attempt) may run again")
            } else {
                XCTAssertEqual(closed?.state, .failed, "the third interrupted worker attempt fails the ticket")
                XCTAssertEqual(closed?.failureKind, WorkTicketFailure.interrupted.rawValue)
            }
        }
    }

    func testDeferredResumesDoNotCountTowardTheWorkerAttemptBound() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for attempt in 1...4 {
            let running = try await store.readmitWorkTicket(
                kind: .podcastPreparation, subjectID: "ep", requestSequence: 5, to: .running, at: at(Double(attempt * 100)))
            XCTAssertEqual(running.attemptCount, attempt)
            guard attempt < 4 else { break }
            _ = try await store.deferRunningWorkTicket(
                subjectID: "ep", requestSequence: 5, attemptCount: attempt,
                until: at(Double(attempt * 100 + 50)), reason: .providerUnavailable, at: at(Double(attempt * 100 + 1)))
        }
        _ = try await store.reconcileWorkTickets(now: at(500), sequenceFloor: 0, importedDeferrals: [])
        let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(ticket?.state, .pending)
        XCTAssertEqual(ticket?.attemptCount, 4)
    }

    func testNewerSequenceRetryStartsAtZeroAndOldWritesAreIgnored() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        _ = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 2, to: .running, at: at(0))
        _ = try await store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 2, to: .failed,
            failureKind: "retryable", lastFailureMessage: "boom", at: at(1))

        let retry = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 4, to: .pending, at: at(2))
        XCTAssertEqual(retry.attemptCount, 0, "a newer-sequence retry starts at zero")
        XCTAssertEqual(retry.state, .pending)

        let late = try await store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 2, to: .cancelled, at: at(3))
        XCTAssertEqual(late, retry, "a write from the superseded request changes nothing")
    }

    func testCancellingWhileQueuedLeavesCancelledWithNoAttempt() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for kind in [WorkTicketKind.podcastPreparation, .articlePreparation] {
            _ = try await store.readmitWorkTicket(kind: kind, subjectID: "q", requestSequence: 6, to: .pending, at: at(0))
            let cancelled = try await store.applyWorkTicketTransition(
                kind: kind, subjectID: "q", requestSequence: 6, to: .cancelled, at: at(1))
            XCTAssertEqual(cancelled.state, .cancelled)
            XCTAssertEqual(cancelled.attemptCount, 0)
        }
    }

    func testDownloadReconcileKeepsItsOwnBound() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var ticket = try await store.issueWorkTicket(kind: .podcastDownload, subjectID: "dl", requestedAt: at(0))
        ticket.state = .running
        ticket.attemptCount = 1
        try await store.upsertWorkTicket(ticket)
        _ = try await store.reconcileWorkTickets(now: at(10), sequenceFloor: 0, importedDeferrals: [])
        let closed = try await store.workTicket(kind: .podcastDownload, subjectID: "dl")
        XCTAssertEqual(closed?.state, .pending)
        XCTAssertEqual(closed?.attemptCount, 2, "downloads still count the interrupted start")
    }

    // MARK: - Startup interruption

    private func admitRunning(_ store: LocalLibraryStore, sequence: Int, at time: TimeInterval,
                               policySnapshot: Data? = nil) async throws -> WorkTicket {
        _ = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: sequence,
            policySnapshot: policySnapshot, to: .pending, at: at(time))
        return try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: sequence,
            to: .running, at: at(time + 1))
    }

    func testStartupInterruptionParksWithTheRecordedBackoffsAndNeverTouchesWaitCounters() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let frozenPolicy = Data("frozen-policy".utf8)
        // First failed admitted attempt: 15 minutes.
        let first = try await admitRunning(store, sequence: 11, at: 0, policySnapshot: frozenPolicy)
        _ = try await store.applyWorkTicketTransition(kind: .podcastPreparation,
            subjectID: "ep", requestSequence: 11, to: .running, lastFailureMessage: "old diagnostic", at: at(2))
        let parkedFirst = try await store.deferRunningWorkTicketForStartupInterruption(
            subjectID: "ep", requestSequence: 11, attemptCount: first.attemptCount, at: at(100))
        XCTAssertEqual(parkedFirst?.state, .deferred)
        XCTAssertEqual(parkedFirst?.failureKind, WorkTicketStartupInterruption.interrupted.rawValue)
        XCTAssertEqual(parkedFirst?.nextEligibleAt, at(100 + 15 * 60),
                       "the first startup-interrupted attempt waits 15 minutes")
        XCTAssertNil(parkedFirst?.firstDeferredAt, "a startup wait never touches firstDeferredAt")
        XCTAssertNil(parkedFirst?.deferralCount, "a startup wait never touches deferralCount")
        XCTAssertEqual(parkedFirst?.policySnapshot, frozenPolicy, "the admitted settings stay frozen")
        XCTAssertEqual(parkedFirst?.requestSequence, 11, "the original request sequence is retained")

        for state in [WorkTicketState.pending, .running] {
            let early = try await store.readmitWorkTicket(kind: .podcastPreparation,
                subjectID: "ep", requestSequence: 11, to: state, at: at(999))
            XCTAssertEqual(early, parkedFirst, "queueing and early dispatch leave the parked generation intact")
            for sequence in [nil, 10] as [Int?] {
                let unowned = try await store.applyWorkTicketTransition(kind: .podcastPreparation,
                    subjectID: "ep", requestSequence: sequence, to: state, at: at(1_000))
                XCTAssertEqual(unowned, parkedFirst, "dispatch still needs the parked sequence at the deadline")
            }
        }
        let pendingAtDeadline = try await store.readmitWorkTicket(kind: .podcastPreparation,
            subjectID: "ep", requestSequence: 11, to: .pending, at: at(1_000))
        XCTAssertEqual(pendingAtDeadline, parkedFirst)

        // Second failed admitted attempt: 60 minutes.
        let second = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 11, to: .running, at: at(1_000))
        XCTAssertEqual(second.state, .running)
        XCTAssertEqual(second.attemptCount, 2)
        XCTAssertNil(second.failureKind)
        XCTAssertNil(second.lastFailureMessage)
        XCTAssertNil(second.nextEligibleAt)
        let persisted = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(persisted, second)
        let parkedSecond = try await store.deferRunningWorkTicketForStartupInterruption(
            subjectID: "ep", requestSequence: 11, attemptCount: second.attemptCount, at: at(2_000))
        XCTAssertEqual(parkedSecond?.nextEligibleAt, at(2_000 + 60 * 60),
                       "the second startup-interrupted attempt waits 60 minutes")
        XCTAssertNil(parkedSecond?.deferralCount)

        // A startup wait is not a labelling wait, and reconciliation leaves
        // the parked ticket deferred with its deadline rather than closing it.
        XCTAssertNil(LabellingWait(parkedSecond!), "a startup wait never reads as a labeller wait")
        _ = try await store.reconcileWorkTickets(now: at(3_000), sequenceFloor: 0, importedDeferrals: [])
        let relaunched = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(relaunched?.state, .deferred)
        XCTAssertEqual(relaunched?.nextEligibleAt, at(2_000 + 60 * 60))
        XCTAssertEqual(relaunched?.failureKind, WorkTicketStartupInterruption.interrupted.rawValue)
    }

    func testTerminalTransitionsRetireStartupWaitAndKeepNewFailure() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        for (sequence, state) in [(7, WorkTicketState.cancelled), (8, .failed)] {
            let running = try await admitRunning(store, sequence: sequence, at: 0)
            _ = try await store.applyWorkTicketTransition(kind: .podcastPreparation,
                subjectID: "ep", requestSequence: sequence, to: .running,
                lastFailureMessage: "old diagnostic", at: at(2))
            let parked = try await store.deferRunningWorkTicketForStartupInterruption(
                subjectID: "ep", requestSequence: sequence, attemptCount: running.attemptCount, at: at(10))
            XCTAssertEqual(parked?.state, .deferred)
            let failureKind = state == .failed ? "new-failure" : nil
            let failureMessage = state == .failed ? "new diagnostic" : nil
            // Withdrawal cancels by subject, while the failure belongs to this request.
            let settled = try await store.applyWorkTicketTransition(kind: .podcastPreparation,
                subjectID: "ep", requestSequence: state == .cancelled ? nil : sequence, to: state,
                failureKind: failureKind, lastFailureMessage: failureMessage, at: at(11))
            XCTAssertEqual(settled.state, state)
            XCTAssertEqual(settled.attemptCount, 1)
            XCTAssertNil(settled.nextEligibleAt)
            XCTAssertEqual(settled.failureKind, failureKind)
            XCTAssertEqual(settled.lastFailureMessage, failureMessage)
            let persisted = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
            XCTAssertEqual(persisted, settled)
        }
    }

    func testThirdStartupInterruptedAdmittedAttemptIsExhaustedAndLeavesRetry() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var attemptCount = 0
        let times: [TimeInterval] = [100, 1_100, 5_000]
        for attempt in 1...3 {
            let running = try await store.readmitWorkTicket(
                kind: .podcastPreparation, subjectID: "ep", requestSequence: 4,
                to: .running, at: at(times[attempt - 1]))
            attemptCount = running.attemptCount
            guard attempt < 3 else { break }
            let parked = try await store.deferRunningWorkTicketForStartupInterruption(
                subjectID: "ep", requestSequence: 4, attemptCount: running.attemptCount,
                at: at(times[attempt - 1] + 1))
            XCTAssertNotNil(parked, "attempt \(attempt) may park")
        }
        // The third failed admitted attempt is not parked: the caller fails
        // it, which is what leaves its actionable Retry.
        let exhausted = try await store.deferRunningWorkTicketForStartupInterruption(
            subjectID: "ep", requestSequence: 4, attemptCount: attemptCount, at: at(5_001))
        XCTAssertNil(exhausted, "the third startup-interrupted admitted attempt is exhausted")
        let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(ticket?.state, .running, "exhaustion leaves the ticket for the caller's terminal write")
    }

    func testStartupInterruptionGenerationChecksRefuseStaleTickets() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let running = try await admitRunning(store, sequence: 8, at: 0)
        // A stale attempt count, a stale sequence and a ticket that is no
        // longer running all park nothing and change nothing.
        for stale in [
            (running.requestSequence + 1, running.attemptCount),
            (running.requestSequence, running.attemptCount + 1)
        ] {
            let refused = try await store.deferRunningWorkTicketForStartupInterruption(
                subjectID: "ep", requestSequence: stale.0, attemptCount: stale.1, at: at(10))
            XCTAssertNil(refused)
        }
        _ = try await store.applyWorkTicketTransition(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: running.requestSequence,
            to: .failed, failureKind: "terminal", at: at(20))
        let afterFailure = try await store.deferRunningWorkTicketForStartupInterruption(
            subjectID: "ep", requestSequence: running.requestSequence, attemptCount: running.attemptCount, at: at(30))
        XCTAssertNil(afterFailure, "a ticket that already settled cannot be resurrected by a startup deferral")
        let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(ticket?.state, .failed)
    }

    func testStartupInterruptionSubtractsProviderWaitsLikeReconciliation() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // Two admitted attempts, one of which the provider waited on: the
        // startup attempt counts as the first, so it takes the first backoff.
        let first = try await admitRunning(store, sequence: 6, at: 0)
        _ = try await store.deferRunningWorkTicket(
            subjectID: "ep", requestSequence: 6, attemptCount: first.attemptCount,
            until: at(60), reason: .providerUnavailable, at: at(5))
        let second = try await store.readmitWorkTicket(
            kind: .podcastPreparation, subjectID: "ep", requestSequence: 6, to: .running, at: at(100))
        XCTAssertEqual(second.attemptCount, 2)
        XCTAssertEqual(second.failureKind, WorkTicketDeferralReason.providerUnavailable.rawValue)
        XCTAssertEqual(second.nextEligibleAt, at(60))
        XCTAssertEqual(second.firstDeferredAt, at(5))
        XCTAssertEqual(second.deferralCount, 1)
        let parked = try await store.deferRunningWorkTicketForStartupInterruption(
            subjectID: "ep", requestSequence: 6, attemptCount: second.attemptCount, at: at(200))
        XCTAssertEqual(parked?.nextEligibleAt, at(200 + 15 * 60),
                       "a real provider wait is subtracted, so the startup attempt takes the first backoff")
    }

    func testImportedDeferralRequiresItsRecordedSequenceAgainstTheDurableTicket() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // No ticket yet: a deferral that recorded its original sequence
        // imports as the pending reservation it was paired with.
        let imported = try await store.reconcileWorkTickets(
            now: at(0), sequenceFloor: 100,
            importedDeferrals: [WorkTicketImportedDeferral(
                subjectID: "ep", policySnapshot: Data("frozen".utf8), requestSequence: 120)])
        XCTAssertEqual(imported.importedDeferralCount, 1)
        let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(ticket?.requestSequence, 120, "the preference's own sequence is the ticket's")
        XCTAssertEqual(ticket?.state, .pending)

        // A legacy deferral without a sequence still recovers when there is no
        // ticket to conflict with, and the ticket still wins when there is.
        let legacy = try await store.reconcileWorkTickets(
            now: at(10), sequenceFloor: 0,
            importedDeferrals: [WorkTicketImportedDeferral(subjectID: "legacy")])
        XCTAssertEqual(legacy.importedDeferralCount, 1)
        let stale = try await store.reconcileWorkTickets(
            now: at(20), sequenceFloor: 0,
            importedDeferrals: [WorkTicketImportedDeferral(
                subjectID: "ep", policySnapshot: Data("other".utf8), requestSequence: 999)])
        XCTAssertEqual(stale.importedDeferralCount, 0,
                       "a mismatched preference cannot overwrite or re-seed the durable ticket")
        let unchanged = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(unchanged?.requestSequence, 120)
        XCTAssertEqual(unchanged?.policySnapshot, Data("frozen".utf8))
    }

    func testOnlyMatchingPreferenceCanFillABareReservationAndKeepsItsDeadline() async throws {
        let (store, url) = try makeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try await store.upsertWorkTicket(WorkTicket(kind: .podcastPreparation, subjectID: "ep",
            requestSequence: 50, nextEligibleAt: at(500), requestedAt: at(1), updatedAt: at(1)))
        let snapshot = Data("frozen snapshot".utf8)
        let processing = Data("off peak".utf8)
        for sequence in [nil, 49] {
            _ = try await store.reconcileWorkTickets(now: at(2), sequenceFloor: 50, importedDeferrals: [
                WorkTicketImportedDeferral(subjectID: "ep", policySnapshot: snapshot,
                    processingPolicy: processing, requestSequence: sequence, nextEligibleAt: at(100))
            ])
            let current = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
            XCTAssertNil(current?.policySnapshot)
            XCTAssertEqual(current?.nextEligibleAt, at(500))
        }
        _ = try await store.reconcileWorkTickets(now: at(3), sequenceFloor: 50, importedDeferrals: [
            WorkTicketImportedDeferral(subjectID: "ep", policySnapshot: snapshot,
                processingPolicy: processing, requestSequence: 50, nextEligibleAt: at(100))
        ])
        let matched = try await store.workTicket(kind: .podcastPreparation, subjectID: "ep")
        XCTAssertEqual(matched?.policySnapshot, snapshot)
        XCTAssertEqual(matched?.processingPolicy, processing)
        XCTAssertEqual(matched?.requestSequence, 50)
        XCTAssertEqual(matched?.attemptCount, 0)
        XCTAssertEqual(matched?.nextEligibleAt, at(500))
    }
}
