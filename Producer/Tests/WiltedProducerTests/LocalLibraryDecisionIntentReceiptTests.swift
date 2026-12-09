import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
@testable import WiltedProducer

/// The write-ahead receipt ledger for generic phone decisions on the Mac.
final class LocalLibraryDecisionIntentReceiptTests: XCTestCase {
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeStore(_ name: String = #function) throws -> (LocalLibraryStore, URL, URL) {
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-decision-receipts-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("library.sqlite")
        return (try LocalLibraryStore(url: url), url, directory)
    }

    private func id(_ raw: String) throws -> ItemID { try ItemID(rawValue: raw) }

    private func keep(_ entry: String, id: String, createdAt: Date? = nil) throws -> LibraryIntent {
        try LibraryIntent(
            id: id, deviceID: "phone", createdAt: createdAt ?? clock, action: .keep(entryID: ItemID(rawValue: entry)))
    }

    private func reorder(_ entry: String, after anchor: String?, id: String) throws -> LibraryIntent {
        try LibraryIntent(
            id: id, deviceID: "phone", createdAt: clock,
            action: .reorder(entryID: ItemID(rawValue: entry), afterEntryID: anchor.map { try ItemID(rawValue: $0) }))
    }

    func testBegunReceiptSurvivesReopenAndCompletionIsFinal() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let intent = try keep("ep-a", id: "k-1")
        let applied = try IntentOutcome.applied(for: intent, at: clock)

        let begun = try await store.beginDecisionIntentReceipt(intent, outcome: applied, completed: false, now: clock)
        XCTAssertEqual(begun.phase, .begun)

        let reopened = try LocalLibraryStore(url: url)
        let found = try await reopened.decisionIntentReceipt(for: intent)
        XCTAssertEqual(found, begun, "a begun receipt is durable before any effect")

        let done = try await reopened.completeDecisionIntentReceipt(intentID: intent.id, outcome: nil)
        XCTAssertTrue(done.isComplete)
        let rejected = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonFailed, at: clock)
        let again = try await reopened.completeDecisionIntentReceipt(intentID: intent.id, outcome: rejected)
        XCTAssertEqual(again.outcome, applied, "a complete receipt never changes")

        let afterReopen = try await LocalLibraryStore(url: url).decisionIntentReceipt(for: intent)
        XCTAssertEqual(afterReopen?.outcome, applied)
        XCTAssertEqual(afterReopen?.phase, .complete)
    }

    func testRejectionAndExpiryAreStoredCompleteInOneStepAndBeginKeepsTheFirstReceipt() async throws {
        let (store, _, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let intent = try keep("ep-a", id: "k-2")
        let rejection = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonNotApplicable, at: clock)

        let first = try await store.beginDecisionIntentReceipt(intent, outcome: rejection, completed: true, now: clock)
        XCTAssertTrue(first.isComplete)
        let applied = try IntentOutcome.applied(for: intent, at: clock)
        let second = try await store.beginDecisionIntentReceipt(intent, outcome: applied, completed: false, now: clock)
        XCTAssertEqual(second.outcome, rejection, "a later state change cannot replace the stored rejection")
        XCTAssertTrue(second.isComplete)
    }

    func testReusedIntentIDWithOtherContentIsRefused() async throws {
        let (store, _, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let intent = try keep("ep-a", id: "k-3")
        _ = try await store.beginDecisionIntentReceipt(
            intent, outcome: .applied(for: intent, at: clock), completed: false, now: clock)

        let other = try keep("ep-b", id: "k-3")
        do {
            _ = try await store.decisionIntentReceipt(for: other)
            XCTFail("a reused id must not read as the stored receipt")
        } catch {
            XCTAssertEqual(error as? DecisionIntentReceiptError, .intentIDReused)
        }
    }

    func testFailuresAreCountedWhenTheyHappenAndSurviveAReopenSoTheThirdCompletesAsFailed() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let intent = try keep("ep-a", id: "k-4")
        let applied = try IntentOutcome.applied(for: intent, at: clock)
        _ = try await store.beginDecisionIntentReceipt(intent, outcome: applied, completed: false, now: clock)
        let failed = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonFailed, at: clock)

        for count in 1...2 {
            let receipt = try await store.recordDecisionIntentFailure(intentID: intent.id, failedOutcome: failed)
            XCTAssertEqual(receipt.failures, count)
            XCTAssertFalse(receipt.isComplete, "failure \(count) is retried")
        }
        // A relaunch: the count is in the receipt row, not in memory.
        let reopened = try LocalLibraryStore(url: url)
        let third = try await reopened.recordDecisionIntentFailure(intentID: intent.id, failedOutcome: failed)
        XCTAssertTrue(third.isComplete)
        XCTAssertEqual(third.outcome, failed)
        let stored = try await LocalLibraryStore(url: url).decisionIntentReceipt(for: intent)
        XCTAssertEqual(stored?.outcome.reason, IntentOutcome.reasonFailed)
        XCTAssertEqual(stored?.failures, 3)
    }

    func testReorderMarkIsWrittenInTheMovesOwnSaveOnABegunReceiptAndAReplayAfterALaterMoveKeepsTheLaterOrder() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (a, b, c, d) = (try id("ep-a"), try id("ep-b"), try id("ep-c"), try id("ep-d"))
        for item in [a, b, c, d] { try await store.addPodcastQueueEpisode(item) }
        let intent = try reorder("ep-d", after: "ep-a", id: "o-1")
        let begun = try await store.beginDecisionIntentReceipt(
            intent, outcome: .applied(for: intent, at: clock), completed: false, now: clock)
        XCTAssertFalse(begun.reorderMoved)

        let marker = DecisionReorderMarker(intentID: intent.id)
        let moved = try await store.movePodcastQueueEntries([d], afterAny: [a], receiptMarker: marker)
        XCTAssertEqual(moved, .moved([a, d, b, c]))
        let stored = try await LocalLibraryStore(url: url).decisionIntentReceipt(for: intent)
        XCTAssertEqual(stored?.reorderMoved, true, "the mark landed with the move")
        XCTAssertEqual(stored?.phase, .begun)
        XCTAssertEqual(stored?.outcome.disposition, .applied)

        // The Mac moves again before the replay; the replay skips the move on the mark.
        let later = try await store.movePodcastQueueEntries([b], afterAny: nil)
        XCTAssertEqual(later, .moved([b, a, d, c]))
        let replay = try await store.decisionIntentReceipt(for: intent)
        XCTAssertEqual(replay?.reorderMoved, true)
        let order = try await store.podcastQueueState().episodeIDs
        XCTAssertEqual(order, [b, a, d, c], "the later Mac order stands")
    }

    func testReorderMarkIsWrittenWhenThePlacementAlreadyHoldsNeverOnARefusalAndNeverOnACompleteReceipt() async throws {
        let (store, _, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (a, b, c) = (try id("ep-a"), try id("ep-b"), try id("ep-c"))
        for item in [a, b, c] { try await store.addPodcastQueueEpisode(item) }
        let unchanged = try reorder("ep-b", after: "ep-a", id: "o-2")
        let refused = try reorder("ep-b", after: "ep-missing", id: "o-3")
        let complete = try reorder("ep-c", after: nil, id: "o-5")
        for intent in [unchanged, refused] {
            _ = try await store.beginDecisionIntentReceipt(
                intent, outcome: .applied(for: intent, at: clock), completed: false, now: clock)
        }
        let rejection = try IntentOutcome.rejected(for: complete, reason: IntentOutcome.reasonNotApplicable, at: clock)
        _ = try await store.beginDecisionIntentReceipt(complete, outcome: rejection, completed: true, now: clock)

        let same = try await store.movePodcastQueueEntries(
            [b], afterAny: [a], receiptMarker: DecisionReorderMarker(intentID: unchanged.id))
        XCTAssertEqual(same, .unchanged)
        let unchangedReceipt = try await store.decisionIntentReceipt(for: unchanged)
        XCTAssertEqual(unchangedReceipt?.reorderMoved, true, "an already-satisfied placement is still a finished step")

        let refusal = try await store.movePodcastQueueEntries(
            [b], afterAny: [try id("ep-missing")], receiptMarker: DecisionReorderMarker(intentID: refused.id))
        XCTAssertEqual(refusal, .notApplicable(.anchorNotQueued))
        let refusedReceipt = try await store.decisionIntentReceipt(for: refused)
        XCTAssertEqual(refusedReceipt?.reorderMoved, false, "a refused move marks nothing")

        _ = try await store.movePodcastQueueEntries(
            [c], afterAny: nil, receiptMarker: DecisionReorderMarker(intentID: complete.id))
        let completeAfter = try await store.decisionIntentReceipt(for: complete)
        XCTAssertEqual(completeAfter?.outcome, rejection)
        XCTAssertEqual(completeAfter?.reorderMoved, false)
    }

    func testAMoveMarkedForAnUnknownReceiptThrowsAndMovesNothing() async throws {
        let (store, _, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (a, b) = (try id("ep-a"), try id("ep-b"))
        for item in [a, b] { try await store.addPodcastQueueEpisode(item) }
        do {
            _ = try await store.movePodcastQueueEntries([b], afterAny: nil, receiptMarker: DecisionReorderMarker(intentID: "none"))
            XCTFail("a mark with no receipt must not pass silently")
        } catch {
            XCTAssertEqual(error as? DecisionIntentReceiptError, .missing)
        }
        let order = try await store.podcastQueueState().episodeIDs
        XCTAssertEqual(order, [a, b])
    }

    // MARK: Guarded audiobook removal

    private func decision(_ raw: String, _ choice: EpisodeDecision, at date: Date) throws -> EpisodeDecisionRecord {
        EpisodeDecisionRecord(episodeID: try id(raw), decision: choice, source: .manual, decidedAt: Timestamp(date))
    }

    func testGuardedAudiobookRemovalRemovesOnceThenReportsAbsentAndKeepsTheOthersInOrder() async throws {
        let (store, _, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (a, book, c) = (try id("ep-a"), try id("book-b"), try id("ep-c"))
        for item in [a, book, c] { try await store.addPodcastQueueEpisode(item) }
        try await store.setCurrentPodcastQueueEpisode(c)
        let skip = try decision("book-b", .skip, at: clock)

        let first = try await store.removeQueuedAudiobook(book, unlessSupersededBy: skip)
        let second = try await store.removeQueuedAudiobook(book, unlessSupersededBy: skip)

        XCTAssertEqual(first, .removed)
        XCTAssertEqual(second, .alreadyAbsent)
        let state = try await store.podcastQueueState()
        XCTAssertEqual(state.episodeIDs, [a, c])
        XCTAssertEqual(state.currentEpisodeID, c, "the current mark stays on its entry")
    }

    func testGuardedAudiobookRemovalLeavesTheQueueAloneWhenANewerOwnerChoiceStands() async throws {
        let (store, _, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (a, book) = (try id("ep-a"), try id("book-b"))
        for item in [a, book] { try await store.addPodcastQueueEpisode(item) }
        let newerKeep = try decision("book-b", .keep, at: clock.addingTimeInterval(10))
        let written = try await store.save(episodeDecision: newerKeep)
        XCTAssertEqual(written, .applied)

        let result = try await store.removeQueuedAudiobook(
            book, unlessSupersededBy: try decision("book-b", .skip, at: clock))

        XCTAssertEqual(result, .superseded)
        let queue = try await store.podcastQueueState().episodeIDs
        XCTAssertEqual(queue, [a, book])
        let stored = try await store.episodeDecision(for: book)
        XCTAssertEqual(stored, newerKeep)
    }

    /// `Fixtures/PreReceiptStore/library.sqlite` was written by the build at 5f57223d, before this ledger.
    func testAStoreWrittenByThePreReceiptBuildOpensWithNoReceiptsAndAcceptsOne() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/PreReceiptStore/library.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path))
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-prereceipt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.sqlite")
        try FileManager.default.copyItem(at: fixture, to: url)

        let store = try LocalLibraryStore(url: url)
        let intent = try keep("ep-a", id: "k-fixture")
        let none = try await store.decisionIntentReceipt(for: intent)
        XCTAssertNil(none, "the older build left no receipt row")
        let queue = try await store.podcastQueueState().episodeIDs
        XCTAssertEqual(queue.count, 2, "the fixture's own data reads back")

        _ = try await store.beginDecisionIntentReceipt(
            intent, outcome: .applied(for: intent, at: clock), completed: false, now: clock)
        let reopened = try await LocalLibraryStore(url: url).decisionIntentReceipt(for: intent)
        XCTAssertEqual(reopened?.phase, .begun)
    }

    func testReceiptRowIsSeparateFromTheNewEpisodeLedgerAndAStoreWithoutItOpensWithNoReceipts() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let intent = try keep("ep-a", id: "k-5")

        // A store written before this ledger existed has no receipt row at all.
        let before = try await LocalLibraryStore(url: url).decisionIntentReceipt(for: intent)
        XCTAssertNil(before)

        _ = try await store.beginDecisionIntentReceipt(
            intent, outcome: .applied(for: intent, at: clock), completed: false, now: clock)
        XCTAssertNotEqual(LocalLibraryStore.decisionIntentReceiptsKey, LocalLibraryStore.newEpisodeIntentReceiptsKey)
        let reopened = try LocalLibraryStore(url: url)
        let found = try await reopened.decisionIntentReceipt(for: intent)
        XCTAssertNotNil(found)
    }

    func testCompleteReceiptsPastRetentionAreDroppedOnTheNextBeginAndBegunOnesStay() async throws {
        let (store, _, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = try keep("ep-a", id: "k-old")
        let pending = try keep("ep-b", id: "k-pending")
        let fresh = try keep("ep-c", id: "k-fresh")
        _ = try await store.beginDecisionIntentReceipt(
            old, outcome: .applied(for: old, at: clock), completed: true, now: clock)
        _ = try await store.beginDecisionIntentReceipt(
            pending, outcome: .applied(for: pending, at: clock), completed: false, now: clock)

        let later = clock.addingTimeInterval(DecisionIntentReceiptLedger.retention + 60)
        _ = try await store.beginDecisionIntentReceipt(
            fresh, outcome: .applied(for: fresh, at: later), completed: true, now: later)

        let oldAfter = try await store.decisionIntentReceipt(for: old)
        let pendingAfter = try await store.decisionIntentReceipt(for: pending)
        XCTAssertNil(oldAfter)
        XCTAssertNotNil(pendingAfter, "an unfinished receipt is never pruned")
    }
}
