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
}
