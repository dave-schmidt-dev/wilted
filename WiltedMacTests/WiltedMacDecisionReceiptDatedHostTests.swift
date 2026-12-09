import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// The model's own decision host with the receipt ledger swapped, so a test can crash the Mac
/// between the receipt writes while every effect still runs through the production dated path.
@MainActor
private final class ReceiptProxyHost: WiltedMacDecisionHost {
    let model: WiltedMacModel
    let receipts: any DecisionIntentReceipting
    /// When set, a removeFromLarder runs the model's audiobook chain with this probe.
    var removalProbe: WiltedMacModel.AudiobookRemovalProbe?
    /// When set, a reorder stops (reports a failed attempt) right after its move save, as a crash would.
    var stopReorderAfterMove = false
    init(model: WiltedMacModel, receipts: any DecisionIntentReceipting) {
        self.model = model
        self.receipts = receipts
    }

    var decisionReceipts: (any DecisionIntentReceipting)? { receipts }
    func preflightOwnerIntent(_ intent: LibraryIntent) async -> WiltedMacDatedDecisionResult? {
        await model.preflightOwnerIntent(intent)
    }
    func applyOwnerIntent(_ intent: LibraryIntent) async -> WiltedMacDatedDecisionResult? {
        if let removalProbe, case .removeFromLarder = intent.action, let store = model.store {
            let id = intent.action.entryID
            let value = EpisodeDecisionRecord(
                episodeID: id, decision: .skip, source: .manual, decidedAt: Timestamp(intent.createdAt))
            return await model.removeAudiobookFromLarder(id, value: value, store: store, dryRun: false, probe: removalProbe)
        }
        return await model.applyOwnerIntent(intent)
    }
    func decisionState(of entryID: ItemID) -> WiltedMacDecisionEntryState { model.decisionState(of: entryID) }
    func keepEntry(_ entryID: ItemID) async -> Bool { await model.keepEntry(entryID) }
    func skipEntry(_ entryID: ItemID) async -> Bool { await model.skipEntry(entryID) }
    func markEntryDone(_ entryID: ItemID) async -> Bool { await model.markEntryDone(entryID) }
    func removeEntryFromLarder(_ entryID: ItemID) async -> Bool { await model.removeEntryFromLarder(entryID) }
    func restoreEntry(_ entryID: ItemID) async -> Bool { await model.restoreEntry(entryID) }
    func reorderQueueEntry(_ entryID: ItemID, after anchor: ItemID?) async -> WiltedMacQueueMoveOutcome {
        await model.reorderQueueEntry(entryID, after: anchor)
    }
    func reorderQueueEntry(
        _ entryID: ItemID, after anchor: ItemID?, receipt: WiltedMacReorderReceipt?
    ) async -> WiltedMacQueueMoveOutcome {
        if stopReorderAfterMove, receipt?.moveCompleted == false {
            _ = await model.reorderLarderOutcome(
                moving: entryID.rawValue, after: anchor?.rawValue, receiptMarker: receipt?.marker)
            return .failed
        }
        return await model.reorderQueueEntry(entryID, after: anchor, receipt: receipt)
    }
    func subscribeFeed(_ url: URL) async -> WiltedMacAddResult { .failed }
    func addArticleLink(_ url: URL) async -> WiltedMacAddResult { .failed }
    func addLink(_ url: URL) async -> WiltedMacAddResult { .failed }
}

/// Every generic phone decision through the production dated host over a real store: a crash at
/// each durable boundary, a restart that reopens the store, and the replay.
@MainActor
final class WiltedMacDecisionReceiptDatedHostTests: XCTestCase {
    private let phone = "iphone"
    private let mac = "mac-test"
    /// The phone's owner-choice time: past, so dated saves are never in the Mac's future.
    private let at = Date(timeIntervalSince1970: 1_700_002_000)

    private var hosts: [ReceiptProxyHost] = []

    private struct Rig {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        /// Four feed episodes (the first two queued) and an imported audiobook, queued last.
        let episodes: [ItemID]
        let book: ItemID
    }

    private enum Boundary: CaseIterable, CustomStringConvertible {
        /// The receipt is begun and nothing else ran.
        case afterBegin
        /// Every effect saved; the receipt is not complete.
        case afterEffect
        var description: String { self == .afterBegin ? "afterBegin" : "afterEffect" }
    }

    private func intent(_ action: LibraryIntent.Action, id: String) throws -> LibraryIntent {
        try LibraryIntent(id: id, deviceID: phone, createdAt: at, action: action)
    }

    private nonisolated static let feedURL = URL(string: "https://feeds.example.test/dated-host.xml")!

    private func episodeID(_ index: Int) throws -> ItemID { try Self.episodeID(index) }

    private nonisolated static func episodeID(_ index: Int) throws -> ItemID {
        try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "episode-\(index)",
            enclosureURL: URL(string: "https://media.example.test/episode-\(index).mp3")!)
    }

    private nonisolated static func seed(_ store: LocalLibraryStore, directory: URL) async throws {
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        try await store.save(feed: try PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Dated host feed", createdAt: created))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        for index in 0..<4 {
            try await store.save(episode: try PodcastEpisode(
                itemID: try episodeID(index), feedID: feedID, feedURL: feedURL, rssGUID: "episode-\(index)",
                title: "Episode \(index)", publishedTime: created,
                enclosureURL: URL(string: "https://media.example.test/episode-\(index).mp3")!,
                enclosureMediaType: "audio/mpeg", createdAt: created))
        }
        let bookID = try ItemID.audiobook(contentDigest: String(repeating: "d", count: 64), layout: "x", volume: 0)
        let mediaURL = directory.appendingPathComponent("book.m4a")
        let assembled = try AudioAssembler().assemble(
            pcm: (0..<(44_100 * 2)).map { Float(0.2 * sin(2 * Double.pi * 220 * Double($0) / 44_100)) },
            itemID: bookID, destinationURL: mediaURL)
        let revision = try AudioRevision(
            itemID: bookID,
            revisionID: try RevisionID.derive(podcastDownloadedAudioItemID: bookID, contentHash: assembled.revision.contentHash),
            durationSeconds: assembled.revision.durationSeconds, byteCount: assembled.revision.byteCount,
            contentHash: assembled.revision.contentHash, mediaType: assembled.revision.mediaType,
            createdAt: created, schemaVersion: 1)
        try await store.saveAudiobookVolumes([AudiobookVolumeSave(
            itemID: bookID, revision: revision, mediaURL: mediaURL, title: "Dune", author: "Herbert",
            chapters: [AudiobookChapterMark(title: "One", startSeconds: 0)],
            sourceFormat: "audio", volumeIndex: 0, volumeCount: 1,
            createdAt: Date(timeIntervalSince1970: 1_700_000_900))])
        try await store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: [try episodeID(0), try episodeID(1), bookID], currentEpisodeID: try episodeID(0)))
    }

    /// Boots one Mac process over `directory`; the first boot seeds the store.
    private func boot(_ directory: URL, seeding: Bool) async throws -> Rig {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                if seeding { try await Self.seed(store, directory: directory) }
                return store
            },
            preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        await model.reloadLibraryRowsForTesting()
        await model.refreshPodcastQueueState()
        let store = try XCTUnwrap(model.store)
        let book = try ItemID.audiobook(contentDigest: String(repeating: "d", count: 64), layout: "x", volume: 0)
        return Rig(model: model, store: store, episodes: try (0..<4).map(episodeID), book: book)
    }

    private func applier(
        _ rig: Rig, receipts: (any DecisionIntentReceipting)? = nil, server: InMemoryLibraryServer,
        configure: (ReceiptProxyHost) -> Void = { _ in }
    ) -> WiltedMacIntentApplier {
        let when = at
        // The applier holds its host weakly, so the test keeps it alive.
        let host = ReceiptProxyHost(model: rig.model, receipts: receipts ?? rig.store)
        configure(host)
        hosts.append(host)
        return WiltedMacIntentApplier(
            host: host,
            ledger: WiltedMacIntentLedger(fileURL: nil, now: { when }),
            book: WiltedMacIntentOutcomeBook(fileURL: nil, now: { when }),
            transport: InMemoryLibraryTransport(deviceID: mac, server: server), now: { when })
    }

    private func outcomes(_ server: InMemoryLibraryServer) async throws -> [IntentOutcome] {
        try await InMemoryLibraryTransport(deviceID: phone, server: server).intentOutcomes()
    }

    /// Stops the first process and starts a second over the same files: the store is reopened.
    private func restart(_ rig: Rig, directory: URL) async throws -> Rig {
        await rig.model.close()
        let next = try await boot(directory, seeding: false)
        addTeardownBlock { await next.model.close() }
        return next
    }

    private func firstRig(_ name: String) async throws -> (Rig, URL) {
        let directory = wiltedTemporaryDirectory(name)
        // A test that restarts closes this process itself; one that does not must close it.
        return (try await boot(directory, seeding: true), directory)
    }

    private func assertManualDecision(
        _ store: LocalLibraryStore, _ id: ItemID, _ decision: EpisodeDecision, at date: Date, _ label: String
    ) async throws {
        let recorded = try await store.episodeDecision(for: id)
        XCTAssertEqual(recorded?.decision, decision, label)
        XCTAssertEqual(recorded?.source, .manual, label)
        XCTAssertEqual(recorded?.decidedAt.date, date, label)
    }

    // MARK: Each kind at each save boundary

    func testEachGenericKindReplaysToItsFirstOutcomeAfterACrashAtEachBoundaryThroughTheProductionHost() async throws {
        enum Kind: String, CaseIterable { case keep, skip, markDone, removePodcast, removeBook, restore, reorder }
        for kind in Kind.allCases {
            for boundary in Boundary.allCases {
                let label = "\(kind.rawValue) \(boundary)"
                let (first, directory) = try await firstRig("dated-\(kind.rawValue)-\(boundary)")
                let e = first.episodes
                let target: ItemID
                let action: LibraryIntent.Action
                switch kind {
                case .keep: target = e[2]; action = .keep(entryID: target)
                case .skip: target = e[3]; action = .skip(entryID: target)
                case .markDone: target = e[1]; action = .markDone(entryID: target)
                case .removePodcast: target = e[1]; action = .removeFromLarder(entryID: target)
                case .removeBook: target = first.book; action = .removeFromLarder(entryID: target)
                case .restore:
                    target = e[3]; action = .restore(entryID: target)
                    _ = try await first.store.manuallyCompleteEpisodes([target], at: Timestamp(at.addingTimeInterval(-60)))
                    await first.model.reloadLibraryRowsForTesting()
                    XCTAssertEqual(first.model.decisionState(of: target), .retired, label)
                case .reorder: target = e[1]; action = .reorder(entryID: target, afterEntryID: nil)
                }
                if kind == .removeBook {
                    XCTAssertEqual(first.model.episodes.first { $0.id == target.rawValue }?.isAudiobook, true, label)
                }
                let decision = try intent(action, id: "i-\(kind.rawValue)-\(boundary)")
                let server = InMemoryLibraryServer(writerDeviceID: mac)
                let crashing = CrashingReceipts(base: first.store)
                if boundary == .afterBegin { await crashing.crash(afterBegin: 1) } else { await crashing.crash(beforeComplete: 1) }

                do {
                    try await applier(first, receipts: crashing, server: server).apply(decision)
                    XCTFail("\(label): the injected crash must stop the first run")
                } catch {}
                let early = try await outcomes(server)
                XCTAssertTrue(early.isEmpty, "\(label): nothing is published from a begun receipt")

                let second = try await restart(first, directory: directory)
                try await applier(second, server: server).apply(decision)

                let published = try await outcomes(server)
                XCTAssertEqual(published.map(\.intentID), [decision.id], label)
                XCTAssertEqual(published.first?.disposition, .applied, label)
                try await assertEndState(kind.rawValue, second, target: target, label: label)
                let receipt = try await second.store.decisionIntentReceipt(for: decision)
                XCTAssertEqual(receipt?.phase, .complete, label)
            }
        }
    }

    private func assertEndState(_ kind: String, _ rig: Rig, target: ItemID, label: String) async throws {
        let queue = try await rig.store.podcastQueueState().episodeIDs
        let removal = try await rig.store.removalKind(for: target)
        switch kind {
        case "keep":
            XCTAssertTrue(queue.contains(target), label)
            try await assertManualDecision(rig.store, target, .keep, at: at, label)
        case "skip":
            XCTAssertEqual(removal, .retired, label)
            try await assertManualDecision(rig.store, target, .skip, at: at, label)
        case "markDone", "removePodcast":
            XCTAssertEqual(removal, .retired, label)
            XCTAssertFalse(queue.contains(target), label)
            try await assertManualDecision(rig.store, target, .skip, at: at, label)
        case "removeBook":
            XCTAssertFalse(queue.contains(target), "\(label): the book left the queue")
            try await assertManualDecision(rig.store, target, .skip, at: at, label)
            XCTAssertEqual(queue, [rig.episodes[0], rig.episodes[1]], "\(label): nothing else moved")
        case "restore":
            XCTAssertNil(removal, label)
            try await assertManualDecision(rig.store, target, .keep, at: at, label)
        default:
            XCTAssertEqual(queue, [target, rig.episodes[0], rig.book], "\(label): the move ran once")
            try await assertManualDecision(rig.store, target, .keep, at: at, label)
        }
    }

    // MARK: An interruption right after each production effect save

    private enum Stop: String, CaseIterable {
        case bookAfterQueueRemoval, bookAfterSkipSave, reorderAfterMove
    }

    /// The audiobook chain has two saves and the reorder two (move, then owner Keep); each is
    /// interrupted in turn, the store is reopened, and the replay must leave one effect in durable state.
    func testAnInterruptionRightAfterEachEffectSaveFinishesTheChainOnceOnReplay() async throws {
        for stop in Stop.allCases {
            let (first, directory) = try await firstRig("dated-stop-\(stop.rawValue)")
            let target = stop == .reorderAfterMove ? first.episodes[1] : first.book
            let action: LibraryIntent.Action = stop == .reorderAfterMove
                ? .reorder(entryID: target, afterEntryID: nil) : .removeFromLarder(entryID: target)
            let decision = try intent(action, id: "i-stop-\(stop.rawValue)")
            let server = InMemoryLibraryServer(writerDeviceID: mac)

            do {
                try await applier(first, server: server) { host in
                    switch stop {
                    case .bookAfterQueueRemoval:
                        host.removalProbe = WiltedMacModel.AudiobookRemovalProbe(stopAfterQueueRemoval: true)
                    case .bookAfterSkipSave:
                        host.removalProbe = WiltedMacModel.AudiobookRemovalProbe(stopAfterSkipSave: true)
                    case .reorderAfterMove:
                        host.stopReorderAfterMove = true
                    }
                }.apply(decision)
                XCTFail("\(stop): the interruption must stop the first run")
            } catch is WiltedMacIntentApplier.EffectPending {}
            let early = try await outcomes(server)
            XCTAssertTrue(early.isEmpty, "\(stop): nothing is published from a begun receipt")
            // The first save is already durable at the interruption.
            let queueNow = try await first.store.podcastQueueState().episodeIDs
            if stop == .reorderAfterMove {
                XCTAssertEqual(queueNow, [target, first.episodes[0], first.book], "\(stop): the move landed")
                let receipt = try await first.store.decisionIntentReceipt(for: decision)
                XCTAssertEqual(receipt?.reorderMoved, true, "\(stop): the mark landed with the move")
                let keep = try await first.store.episodeDecision(for: target)
                XCTAssertNil(keep, "\(stop): the Keep had not landed")
            } else {
                XCTAssertFalse(queueNow.contains(target), "\(stop): the queue removal landed")
            }

            let second = try await restart(first, directory: directory)
            try await applier(second, server: server).apply(decision)

            let published = try await outcomes(server)
            XCTAssertEqual(published.map(\.disposition), [.applied], "\(stop)")
            try await assertEndState(stop == .reorderAfterMove ? "reorder" : "removeBook", second, target: target, label: "\(stop)")
            let receipt = try await second.store.decisionIntentReceipt(for: decision)
            XCTAssertEqual(receipt?.phase, .complete, "\(stop)")
            XCTAssertEqual(receipt?.failures, 1, "\(stop): the interruption reported one failed attempt")
        }
    }

    /// A newer Keep that commits just before the guarded removal keeps the book queued, and the older
    /// Remove's stored outcome still completes (the decision was admitted before the Keep).
    func testANewerKeepInterleavedBeforeTheGuardedAudiobookRemovalKeepsTheBookQueued() async throws {
        let (first, _) = try await firstRig("dated-book-newer-keep")
        addTeardownBlock { await first.model.close() }
        let book = first.book
        let decision = try intent(.removeFromLarder(entryID: book), id: "i-book-newer-keep")
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let newer = at.addingTimeInterval(100)
        let store = first.store

        try await applier(first, server: server) { host in
            host.removalProbe = WiltedMacModel.AudiobookRemovalProbe(beforeQueueRemoval: {
                _ = try? await store.save(episodeDecision: EpisodeDecisionRecord(
                    episodeID: book, decision: .keep, source: .manual, decidedAt: Timestamp(newer)))
            })
        }.apply(decision)

        let queue = try await first.store.podcastQueueState().episodeIDs
        XCTAssertTrue(queue.contains(book), "the older Remove did not take the newly kept book off the queue")
        try await assertManualDecision(first.store, book, .keep, at: newer, "the newer Keep stands")
        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.disposition), [.applied], "the begun receipt's stored answer completes")
    }

    // MARK: A reorder interrupted between its move and its Keep

    func testAReorderInterruptedAfterItsMoveResumesOnlyTheKeepAndANewerSkipStands() async throws {
        let (first, directory) = try await firstRig("dated-reorder-newer-skip")
        let target = first.episodes[1]
        let decision = try intent(.reorder(entryID: target, afterEntryID: nil), id: "i-reorder-newer")
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        // The begun receipt was saved first; the move and its mark landed in one save; the Keep did not.
        _ = try await first.store.beginDecisionIntentReceipt(
            decision, outcome: try .applied(for: decision, at: at), completed: false, now: at)
        _ = try await first.store.movePodcastQueueEntries(
            [target], afterAny: nil, receiptMarker: DecisionReorderMarker(intentID: decision.id))
        // The owner's newer Skip arrives before the replay.
        let newer = at.addingTimeInterval(100)
        let skipped = try await first.store.save(episodeDecision: EpisodeDecisionRecord(
            episodeID: target, decision: .skip, source: .manual, decidedAt: Timestamp(newer)))
        XCTAssertEqual(skipped, .applied)

        let second = try await restart(first, directory: directory)
        try await applier(second, server: server).apply(decision)

        try await assertManualDecision(second.store, target, .skip, at: newer, "the newer Skip stands")
        let queue = try await second.store.podcastQueueState().episodeIDs
        XCTAssertEqual(queue.first, target, "the move is not repeated or undone")
        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.disposition), [.applied], "the begun receipt's stored answer is published")
    }

    func testACrashAfterTheReorderKeepThenANewerSkipThenReplayKeepsTheSkip() async throws {
        let (first, directory) = try await firstRig("dated-reorder-after-keep")
        let target = first.episodes[1]
        let decision = try intent(.reorder(entryID: target, afterEntryID: nil), id: "i-reorder-after-keep")
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let crashing = CrashingReceipts(base: first.store)
        await crashing.crash(beforeComplete: 1)
        do { try await applier(first, receipts: crashing, server: server).apply(decision); XCTFail("must crash") } catch {}
        try await assertManualDecision(first.store, target, .keep, at: at, "the Keep landed before the crash")
        let newer = at.addingTimeInterval(100)
        _ = try await first.store.save(episodeDecision: EpisodeDecisionRecord(
            episodeID: target, decision: .skip, source: .manual, decidedAt: Timestamp(newer)))

        let second = try await restart(first, directory: directory)
        try await applier(second, server: server).apply(decision)

        try await assertManualDecision(second.store, target, .skip, at: newer, "the replay does not write a later Keep")
        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.disposition), [.applied])
    }

    // MARK: Races after the begun write

    func testADecisionOvertakenAfterItsBegunWriteSkipsItsEffectAndCompletesWithTheStoredOutcome() async throws {
        let (first, directory) = try await firstRig("dated-overtaken")
        let target = first.episodes[2]
        let decision = try intent(.keep(entryID: target), id: "i-overtaken")
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let crashing = CrashingReceipts(base: first.store)
        await crashing.crash(afterBegin: 1)
        do { try await applier(first, receipts: crashing, server: server).apply(decision); XCTFail("must crash") } catch {}
        let newer = at.addingTimeInterval(100)
        _ = try await first.store.save(episodeDecision: EpisodeDecisionRecord(
            episodeID: target, decision: .skip, source: .manual, decidedAt: Timestamp(newer)))

        let second = try await restart(first, directory: directory)
        try await applier(second, server: server).apply(decision)

        // The phone's decision was admitted; a later choice overrode it. The effect is a no-op and the
        // stored first answer is what completes and publishes.
        let published = try await outcomes(server)
        XCTAssertEqual(published.map(\.disposition), [.applied])
        try await assertManualDecision(second.store, target, .skip, at: newer, "the newer choice stands")
        let queue = try await second.store.podcastQueueState().episodeIDs
        XCTAssertFalse(queue.contains(target))
        let receipt = try await second.store.decisionIntentReceipt(for: decision)
        XCTAssertEqual(receipt?.phase, .complete)
        XCTAssertEqual(receipt?.outcome.disposition, .applied)
    }

    func testAReorderWhoseAnchorIsNotQueuedIsRejectedAtPreflightAsOneCompleteReceipt() async throws {
        let (first, _) = try await firstRig("dated-reorder-refused")
        let target = first.episodes[1]
        // The anchor is not queued, so the preflight rejects it before any begun write.
        let decision = try intent(.reorder(entryID: target, afterEntryID: first.episodes[3]), id: "i-reorder-refused")
        let server = InMemoryLibraryServer(writerDeviceID: mac)
        let queueBefore = try await first.store.podcastQueueState().episodeIDs

        try await applier(first, server: server).apply(decision)

        addTeardownBlock { await first.model.close() }
        let published = try await outcomes(server)
        XCTAssertEqual(published.first?.disposition, .rejected)
        XCTAssertEqual(published.first?.reason, IntentOutcome.reasonNotApplicable)
        let queue = try await first.store.podcastQueueState().episodeIDs
        XCTAssertEqual(queue, queueBefore)
        let receipt = try await first.store.decisionIntentReceipt(for: decision)
        XCTAssertEqual(receipt?.phase, .complete)
        XCTAssertEqual(receipt?.outcome.disposition, .rejected)
        let keep = try await first.store.episodeDecision(for: target)
        XCTAssertNil(keep, "a refused reorder records no owner Keep")
    }
}
