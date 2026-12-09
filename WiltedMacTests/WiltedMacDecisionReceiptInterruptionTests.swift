import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// A receipt ledger that "crashes" the Mac process at a chosen point by throwing, then forwards.
actor CrashingReceipts: DecisionIntentReceipting {
    let base: any DecisionIntentReceipting
    private var crashesAfterBegin = 0
    private var crashesBeforeComplete = 0

    init(base: any DecisionIntentReceipting) { self.base = base }

    func crash(afterBegin: Int = 0, beforeComplete: Int = 0) {
        crashesAfterBegin = afterBegin
        crashesBeforeComplete = beforeComplete
    }

    func decisionIntentReceipt(for intent: LibraryIntent) async throws -> DecisionIntentReceipt? {
        try await base.decisionIntentReceipt(for: intent)
    }

    func beginDecisionIntentReceipt(
        _ intent: LibraryIntent, outcome: IntentOutcome, completed: Bool, now: Date
    ) async throws -> DecisionIntentReceipt {
        let receipt = try await base.beginDecisionIntentReceipt(intent, outcome: outcome, completed: completed, now: now)
        if !completed, crashesAfterBegin > 0 {
            crashesAfterBegin -= 1
            throw CocoaError(.userCancelled)
        }
        return receipt
    }

    func completeDecisionIntentReceipt(intentID: String, outcome: IntentOutcome?) async throws -> DecisionIntentReceipt {
        if crashesBeforeComplete > 0 {
            crashesBeforeComplete -= 1
            throw CocoaError(.userCancelled)
        }
        return try await base.completeDecisionIntentReceipt(intentID: intentID, outcome: outcome)
    }

    func recordDecisionIntentFailure(
        intentID: String, failedOutcome: IntentOutcome
    ) async throws -> DecisionIntentReceipt {
        try await base.recordDecisionIntentFailure(intentID: intentID, failedOutcome: failedOutcome)
    }
}

/// A host whose effects are idempotent state transitions, like the model's under its dated guards.
/// `effects` lists only the transitions that really changed something, so a replayed effect that
/// finds the work done adds nothing. Reorders run through the real store with the receipt marker.
@MainActor
private final class TransitionHost: WiltedMacDecisionHost {
    let store: LocalLibraryStore
    var receipts: (any DecisionIntentReceipting)?
    var states: [ItemID: WiltedMacDecisionEntryState] = [:]
    private(set) var effects: [String] = []
    /// How many of the next effect calls report that they did not take.
    var failingEffects = 0

    init(store: LocalLibraryStore) { self.store = store }

    var decisionReceipts: (any DecisionIntentReceipting)? { receipts ?? store }
    func decisionState(of entryID: ItemID) -> WiltedMacDecisionEntryState { states[entryID] ?? .unknown }

    private func transition(_ name: String, _ entryID: ItemID, from: (WiltedMacDecisionEntryState) -> Bool,
                            to next: WiltedMacDecisionEntryState) -> Bool {
        if failingEffects > 0 { failingEffects -= 1; return false }
        if from(states[entryID] ?? .unknown) {
            states[entryID] = next
            effects.append("\(name) \(entryID.rawValue)")
        }
        return true
    }

    func keepEntry(_ entryID: ItemID) async -> Bool {
        transition("keep", entryID, from: { $0 != .live(queued: true, started: false) },
                   to: .live(queued: true, started: false))
    }
    func skipEntry(_ entryID: ItemID) async -> Bool {
        transition("skip", entryID, from: { $0 != .retired }, to: .retired)
    }
    func markEntryDone(_ entryID: ItemID) async -> Bool {
        transition("markDone", entryID, from: { $0 != .retired }, to: .retired)
    }
    func removeEntryFromLarder(_ entryID: ItemID) async -> Bool {
        transition("remove", entryID, from: { $0 == .live(queued: true, started: false) },
                   to: .live(queued: false, started: false))
    }
    func restoreEntry(_ entryID: ItemID) async -> Bool {
        transition("restore", entryID, from: { $0 == .retired }, to: .live(queued: false, started: false))
    }

    func reorderQueueEntry(_ entryID: ItemID, after anchor: ItemID?) async -> WiltedMacQueueMoveOutcome {
        await reorderQueueEntry(entryID, after: anchor, receipt: nil)
    }

    func reorderQueueEntry(
        _ entryID: ItemID, after anchor: ItemID?, receipt: WiltedMacReorderReceipt?
    ) async -> WiltedMacQueueMoveOutcome {
        if receipt?.moveCompleted == true { return .result(.unchanged) }
        if failingEffects > 0 { failingEffects -= 1; return .failed }
        do {
            let result = try await store.movePodcastQueueEntries(
                [entryID], afterAny: anchor.map { [$0] }, receiptMarker: receipt?.marker)
            if case .moved = result { effects.append("reorder \(entryID.rawValue)") }
            return .result(result)
        } catch { return .failed }
    }

    func subscribeFeed(_ url: URL) async -> WiltedMacAddResult { .failed }
    func addArticleLink(_ url: URL) async -> WiltedMacAddResult { .failed }
    func addLink(_ url: URL) async -> WiltedMacAddResult { .failed }
}

@MainActor
final class WiltedMacDecisionReceiptInterruptionTests: XCTestCase {
    private let phone = "iphone"
    private let mac = "mac-test"
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Process {
        let applier: WiltedMacIntentApplier
        let book: WiltedMacIntentOutcomeBook
    }

    private func entry(_ raw: String) throws -> ItemID { try ItemID(rawValue: raw) }

    private func makeStore(_ name: String) throws -> (LocalLibraryStore, URL) {
        let url = wiltedTemporaryDirectory(name).appendingPathComponent("library.sqlite")
        return (try LocalLibraryStore(url: url), url)
    }

    /// One Mac process: a fresh applier and a fresh outcome book over the shared store and server.
    private func process(
        _ host: TransitionHost, server: InMemoryLibraryServer, now: Date? = nil,
        ledger: WiltedMacIntentLedger? = nil, book existingBook: WiltedMacIntentOutcomeBook? = nil
    ) -> Process {
        let at = now ?? clock
        let book = existingBook ?? WiltedMacIntentOutcomeBook(fileURL: nil, now: { at })
        let applier = WiltedMacIntentApplier(
            host: host, ledger: ledger ?? WiltedMacIntentLedger(fileURL: nil, now: { at }), book: book,
            transport: InMemoryLibraryTransport(deviceID: mac, server: server), now: { at })
        return Process(applier: applier, book: book)
    }

    private func outcomes(_ server: InMemoryLibraryServer) async throws -> [IntentOutcome] {
        try await InMemoryLibraryTransport(deviceID: phone, server: server).intentOutcomes()
    }

    private func intent(_ action: LibraryIntent.Action, id: String, age: TimeInterval = 0) throws -> LibraryIntent {
        try LibraryIntent(id: id, deviceID: phone, createdAt: clock.addingTimeInterval(-age), action: action)
    }

    // MARK: Each kind, crashed after the begun write and after the effect

    func testEachGenericKindReplaysToItsFirstOutcomeWithOneEffectAfterACrashAtEitherSaveBoundary() async throws {
        enum Crash: CaseIterable { case afterBegin, afterEffect }
        let kinds: [(label: String, action: (ItemID) -> LibraryIntent.Action, state: WiltedMacDecisionEntryState, effect: String)] = [
            ("keep", { .keep(entryID: $0) }, .live(queued: false, started: false), "keep"),
            ("skip", { .skip(entryID: $0) }, .live(queued: false, started: false), "skip"),
            ("markDone", { .markDone(entryID: $0) }, .live(queued: true, started: false), "markDone"),
            ("removeFromLarder", { .removeFromLarder(entryID: $0) }, .live(queued: true, started: false), "remove"),
            ("restore", { .restore(entryID: $0) }, .retired, "restore"),
            ("reorder", { .reorder(entryID: $0, afterEntryID: nil) }, .live(queued: true, started: false), "reorder"),
        ]
        for kind in kinds {
            for crash in Crash.allCases {
                let label = "\(kind.label) \(crash)"
                let (store, _) = try makeStore("receipt-kind-\(kind.label)-\(crash)")
                let host = TransitionHost(store: store)
                let target = try entry("ep-target")
                let other = try entry("ep-other")
                try await store.addPodcastQueueEpisode(other)
                try await store.addPodcastQueueEpisode(target)
                host.states[target] = kind.state
                let crashing = CrashingReceipts(base: store)
                host.receipts = crashing
                switch crash {
                case .afterBegin: await crashing.crash(afterBegin: 1)
                case .afterEffect: await crashing.crash(beforeComplete: 1)
                }
                let server = InMemoryLibraryServer(writerDeviceID: mac)
                let decision = try intent(kind.action(target), id: "i-\(kind.label)-\(crash)")

                let first = process(host, server: server)
                do {
                    try await first.applier.apply(decision)
                    XCTFail("\(label): the injected crash must stop the first run")
                } catch {}
                let before = try await outcomes(server)
                XCTAssertTrue(before.isEmpty, "\(label): nothing is published from a begun receipt")

                // A restart: a fresh applier and book over the same durable receipts.
                let second = process(host, server: server)
                try await second.applier.apply(decision)

                let published = try await outcomes(server)
                XCTAssertEqual(published.map(\.intentID), [decision.id], label)
                XCTAssertEqual(published.first?.disposition, .applied, label)
                XCTAssertEqual(host.effects, ["\(kind.effect) \(target.rawValue)"],
                               "\(label): the effect ran once, a replay finds it done")
            }
        }
    }

    func testThreeCrashesAfterTheEffectLandedStillPublishAppliedOnceBecauseACrashIsNotAFailure() async throws {
        let (store, _) = try makeStore("receipt-three-crashes")
        let host = TransitionHost(store: store)
        let target = try entry("ep-target")
        host.states[target] = .live(queued: false, started: false)
        let crashing = CrashingReceipts(base: store)
        host.receipts = crashing
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let decision = try intent(.keep(entryID: target), id: "k-crashes")

        for round in 1...3 {
            await crashing.crash(beforeComplete: 1)
            do {
                try await process(host, server: server).applier.apply(decision)
                XCTFail("crash \(round) must stop the run")
            } catch {}
            let early = try await outcomes(server)
            XCTAssertTrue(early.isEmpty, "nothing is published from a begun receipt")
        }
        try await process(host, server: server).applier.apply(decision)

        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.disposition), [.applied])
        XCTAssertEqual(host.effects, ["keep ep-target"], "the effect ran once")
        let stored = try await store.decisionIntentReceipt(for: decision)
        XCTAssertEqual(stored?.failures, 0, "crashes are not counted")
    }

    func testAReplayOfAnAppliedReorderAfterALaterMacMoveReturnsTheStoredResultAndKeepsTheLaterOrder() async throws {
        let (store, _) = try makeStore("receipt-reorder-later")
        let host = TransitionHost(store: store)
        let (a, b, c, d) = (try entry("ep-a"), try entry("ep-b"), try entry("ep-c"), try entry("ep-d"))
        for item in [a, b, c, d] {
            try await store.addPodcastQueueEpisode(item)
            host.states[item] = .live(queued: true, started: false)
        }
        let crashing = CrashingReceipts(base: store)
        host.receipts = crashing
        await crashing.crash(beforeComplete: 1)
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let decision = try intent(.reorder(entryID: d, afterEntryID: a), id: "o-later")

        do { try await process(host, server: server).applier.apply(decision); XCTFail("must crash") } catch {}
        let afterMove = try await store.podcastQueueState().episodeIDs
        XCTAssertEqual(afterMove, [a, d, b, c])
        _ = try await store.movePodcastQueueEntries([b], afterAny: nil)

        try await process(host, server: server).applier.apply(decision)

        let order = try await store.podcastQueueState().episodeIDs
        XCTAssertEqual(order, [b, a, d, c], "the replay does not move d again")
        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.disposition), [.applied])
        XCTAssertEqual(host.effects, ["reorder ep-d"], "the move ran once")
    }

    // MARK: Rejections, expiry, failures

    func testARejectionReplaysUnchangedAfterAStateChangeAndAReceiptedIntentOutlivesItsExpiryAge() async throws {
        let (store, _) = try makeStore("receipt-rejection")
        let host = TransitionHost(store: store)
        let (retired, live) = (try entry("ep-retired"), try entry("ep-live"))
        host.states[retired] = .retired
        host.states[live] = .live(queued: false, started: false)
        let rejected = try intent(.keep(entryID: retired), id: "k-rejected")
        let kept = try intent(.keep(entryID: live), id: "k-live")

        let firstServer = InMemoryLibraryServer(writerDeviceID: mac)
        let first = process(host, server: firstServer)
        try await first.applier.apply(rejected)
        try await first.applier.apply(kept)

        // The Mac's state changes, a new process starts long after the intents expire, and the
        // phone's outcomes were never stored on this server.
        host.states[retired] = .live(queued: false, started: false)
        let later = clock.addingTimeInterval(IntentRetention.maximumAge + 3_600)
        let secondServer = InMemoryLibraryServer(writerDeviceID: mac)
        let second = process(host, server: secondServer, now: later)
        try await second.applier.apply(rejected)
        try await second.applier.apply(kept)

        let published = Dictionary(uniqueKeysWithValues: try await outcomes(secondServer).map { ($0.intentID, $0) })
        XCTAssertEqual(published["k-rejected"]?.reason, IntentOutcome.reasonNotApplicable,
                       "the stored rejection is returned although the entry would now accept the keep")
        XCTAssertEqual(published["k-live"]?.disposition, .applied, "the stored outcome wins over expiry")
        XCTAssertEqual(host.effects, ["keep ep-live"], "neither replay ran an effect")
    }

    func testAnEffectThatFailsThreeTimesAcrossARelaunchPublishesFailedOnlyAfterTheFinalReceiptWrite() async throws {
        for kind in ["keep", "reorder"] {
            let (store, url) = try makeStore("receipt-three-failures-\(kind)")
            let host = TransitionHost(store: store)
            let target = try entry("ep-target")
            let other = try entry("ep-other")
            try await store.addPodcastQueueEpisode(other)
            try await store.addPodcastQueueEpisode(target)
            host.states[target] = .live(queued: true, started: false)
            host.states[other] = .live(queued: true, started: false)
            // A reorder's move fails by throwing (a store that cannot save); a keep reports the failure.
            host.failingEffects = 3
            let server = InMemoryLibraryServer(writerDeviceID: mac)
            let decision = try intent(
                kind == "keep" ? .keep(entryID: target) : .reorder(entryID: target, afterEntryID: nil), id: "f-\(kind)")
            let before = process(host, server: server)

            for attempt in 1...2 {
                do {
                    try await before.applier.apply(decision)
                    XCTFail("\(kind) attempt \(attempt) must be retried on a later poll")
                } catch let pending as WiltedMacIntentApplier.EffectPending {
                    XCTAssertEqual(pending.failures, attempt, kind)
                }
                let published = try await outcomes(server)
                XCTAssertEqual(published.count, 0, "\(kind): nothing is published before the final receipt write")
            }
            // A relaunch: a new applier over the same store. Only the receipt row carries the count.
            let proc = process(host, server: server)
            try await proc.applier.apply(decision)

            let published = try await outcomes(server)
            XCTAssertEqual(published.count, 1, kind)
            XCTAssertEqual(published.first?.reason, IntentOutcome.reasonFailed, kind)
            XCTAssertTrue(host.effects.isEmpty, kind)

            // After a store reopen the receipt lookup returns the same stored outcome.
            let reopened = try LocalLibraryStore(url: url)
            let stored = try await reopened.decisionIntentReceipt(for: decision)
            XCTAssertEqual(stored?.outcome.reason, IntentOutcome.reasonFailed, kind)
            XCTAssertEqual(stored?.phase, .complete, kind)
            XCTAssertEqual(stored?.failures, 3, kind)
        }
    }

    // MARK: Upgrade from the shared ledger

    func testAnIntentAnOlderBuildBeganWithoutAnOutcomeIsAnsweredFailedAndNeverAppliedAgain() async throws {
        let (store, _) = try makeStore("receipt-old-ledger")
        let host = TransitionHost(store: store)
        let target = try entry("ep-target")
        host.states[target] = .live(queued: false, started: false)
        let decision = try intent(.keep(entryID: target), id: "k-old-ledger")
        // The older build recorded the id in the shared ledger, applied the effect or not, and crashed
        // before it saved an answer.
        let when = clock
        let ledger = WiltedMacIntentLedger(fileURL: nil, now: { when })
        _ = try await ledger.recordIfNew(decision.id)
        let server = InMemoryLibraryServer(writerDeviceID: mac)

        try await process(host, server: server, ledger: ledger).applier.apply(decision)
        try await process(host, server: server, ledger: ledger).applier.apply(decision)

        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.intentID), [decision.id])
        XCTAssertEqual(published.first?.reason, IntentOutcome.reasonFailed)
        XCTAssertTrue(host.effects.isEmpty, "the uncertain intent is not applied again")
        let stored = try await store.decisionIntentReceipt(for: decision)
        XCTAssertEqual(stored?.phase, .complete, "the uncertain answer is itself a stored first result")
    }

    func testAnOldLedgerIntentPastItsExpiryAgeIsCompletedAsExpiredNotFailedAndNeverApplied() async throws {
        let (store, _) = try makeStore("receipt-old-ledger-expired")
        let host = TransitionHost(store: store)
        let target = try entry("ep-target")
        host.states[target] = .live(queued: false, started: false)
        let decision = try intent(.keep(entryID: target), id: "k-old-expired", age: IntentRetention.maximumAge + 3_600)
        let when = clock
        let ledger = WiltedMacIntentLedger(fileURL: nil, now: { when })
        _ = try await ledger.recordIfNew(decision.id)
        let server = InMemoryLibraryServer(writerDeviceID: mac)

        try await process(host, server: server, ledger: ledger).applier.apply(decision)

        let expired = try XCTUnwrap(try IntentRetention.expiryOutcome(for: decision, now: clock))
        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.intentID), [decision.id])
        XCTAssertEqual(published.first?.reason, expired.reason, "expiry is checked before the old-ledger rule")
        XCTAssertNotEqual(published.first?.reason, IntentOutcome.reasonFailed)
        let stored = try await store.decisionIntentReceipt(for: decision)
        XCTAssertEqual(stored?.phase, .complete)
        XCTAssertEqual(stored?.outcome.reason, expired.reason)
        XCTAssertTrue(host.effects.isEmpty)
    }

    func testABookEntryWithoutAReceiptPublishesOnlyThatAnswerAndABegunReceiptClosesOnTheBookEntry() async throws {
        let (store, _) = try makeStore("receipt-book-gap")
        let host = TransitionHost(store: store)
        let (older, begun) = (try entry("ep-older"), try entry("ep-begun"))
        host.states[older] = .live(queued: false, started: false)
        host.states[begun] = .live(queued: false, started: false)
        let olderIntent = try intent(.keep(entryID: older), id: "k-older")
        let begunIntent = try intent(.keep(entryID: begun), id: "k-begun")
        let at = clock
        let book = WiltedMacIntentOutcomeBook(fileURL: nil, now: { at })
        // An older build answered this one: its book entry is its only record.
        let olderAnswer = try IntentOutcome.rejected(for: olderIntent, reason: IntentOutcome.reasonNotApplicable, at: clock)
        try await book.save(olderAnswer, published: false)
        // A begun receipt that also has a book entry: the answer was decided elsewhere.
        let bookAnswer = try IntentOutcome.rejected(for: begunIntent, reason: IntentOutcome.reasonFailed, at: clock)
        try await book.save(bookAnswer, published: false)
        _ = try await store.beginDecisionIntentReceipt(
            begunIntent, outcome: .applied(for: begunIntent, at: clock), completed: false, now: clock)
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let proc = process(host, server: server, book: book)

        try await proc.applier.apply(olderIntent)
        try await proc.applier.apply(begunIntent)

        let published = Dictionary(uniqueKeysWithValues: try await outcomes(server).map { ($0.intentID, $0) })
        XCTAssertEqual(published["k-older"]?.reason, IntentOutcome.reasonNotApplicable)
        XCTAssertEqual(published["k-begun"]?.reason, IntentOutcome.reasonFailed)
        XCTAssertTrue(host.effects.isEmpty, "neither answer ran an effect")
        // The older build's answer is copied into one complete receipt before it was published.
        let copied = try await store.decisionIntentReceipt(for: olderIntent)
        XCTAssertEqual(copied?.phase, .complete)
        XCTAssertEqual(copied?.outcome, olderAnswer)
        let closed = try await store.decisionIntentReceipt(for: begunIntent)
        XCTAssertEqual(closed?.phase, .complete)
        XCTAssertEqual(closed?.outcome, bookAnswer)
    }

    // MARK: Publishing

    func testAFailedBatchedPublishForgetsTheIntentSoTheNextPollRepublishesTheSavedOutcome() async throws {
        let (store, _) = try makeStore("receipt-failed-publish")
        let host = TransitionHost(store: store)
        let target = try entry("ep-target")
        host.states[target] = .live(queued: false, started: false)
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let at = clock
        let book = WiltedMacIntentOutcomeBook(fileURL: nil, now: { at })
        func applier(writer: String) -> WiltedMacIntentApplier {
            WiltedMacIntentApplier(
                host: host, ledger: WiltedMacIntentLedger(fileURL: nil, now: { at }), book: book,
                transport: InMemoryLibraryTransport(deviceID: writer, server: server), now: { at })
        }
        // A transport that is not the writer fails each outcome of the batch, standing in for an outage.
        let offline = applier(writer: "not-the-writer")
        let online = applier(writer: mac)
        let current = ApplierBox(offline)
        let sink = WiltedMacLibraryIntentSink(consumer: { intent in try await current.applier.apply(intent) })
        let decision = try intent(.keep(entryID: target), id: "k-publish")

        do { try await sink.receive(decision); XCTFail("a failed publish must surface") } catch {}
        let offlineOutcomes = try await outcomes(server)
        XCTAssertTrue(offlineOutcomes.isEmpty)
        let saved = await book.entry(for: decision.id)
        XCTAssertEqual(saved?.published, false)

        current.applier = online
        try await sink.receive(decision)

        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.intentID), [decision.id], "the next poll republishes from the book")
        XCTAssertEqual(host.effects, ["keep ep-target"], "the republish did not apply again")
    }

    @MainActor private final class ApplierBox {
        var applier: WiltedMacIntentApplier
        init(_ applier: WiltedMacIntentApplier) { self.applier = applier }
    }
}
