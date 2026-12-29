import Foundation
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac
@testable import WiltedProducer

/// The one awaited Larder reorder: a held durable write keeps the optimistic order, the phone's
/// reorder answers after the write, a stale calculated sort cannot undo a move, and a refused
/// move restores what it changed.
@MainActor
final class WiltedMacLarderReorderTests: XCTestCase {
    private let feedURL = URL(string: "https://feeds.example.test/reorder.xml")!
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    private actor WriteGate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        private(set) var writes = 0

        /// Counts the write; the first one waits for `open()`.
        func arrive() async {
            writes += 1
            guard writes == 1, !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private final class URLBox: @unchecked Sendable {
        var url: URL?
    }

    private struct Rig {
        let model: WiltedMacModel
        let store: LocalLibraryStore
        let ids: [ItemID]
        let storeURL: URL
        var raw: [String] { ids.map(\.rawValue) }
    }

    private func episodeID(_ guid: String) throws -> ItemID {
        try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: guid, enclosureURL: URL(string: "https://media.example.test/\(guid).mp3")!)
    }

    private func saveEpisode(_ guid: String, in store: LocalLibraryStore) async throws -> ItemID {
        let enclosure = URL(string: "https://media.example.test/\(guid).mp3")!
        let id = try episodeID(guid)
        try await store.save(episode: try PodcastEpisode(
            itemID: id, feedID: try ItemID.derivePodcastFeed(from: feedURL), feedURL: feedURL, rssGUID: guid,
            title: "Episode \(guid)", publishedTime: created, enclosureURL: enclosure,
            enclosureMediaType: "audio/mpeg", createdAt: created))
        return id
    }

    /// A model on a real store whose durable queue holds `guids` in that order.
    private func rig(_ name: String, guids: [String]) async throws -> Rig {
        let box = URLBox()
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory(name),
            storeBootstrap: { url in
                box.url = url
                return try LocalLibraryStore(url: url)
            },
            preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let store = try XCTUnwrap(model.store)
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        try await store.save(feed: try PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Show", createdAt: created))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        var ids: [ItemID] = []
        for guid in guids { ids.append(try await saveEpisode(guid, in: store)) }
        try await store.replacePodcastQueue(try PodcastQueueState(episodeIDs: ids))
        await model.reloadLibraryRowsForTesting()
        await model.refreshPodcastQueueState()
        XCTAssertEqual(model.podcastQueueIDs, ids.map(\.rawValue))
        return Rig(model: model, store: store, ids: ids, storeURL: try XCTUnwrap(box.url))
    }

    private func durable(_ store: LocalLibraryStore) async throws -> [String] {
        try await store.podcastQueueState().episodeIDs.map(\.rawValue)
    }

    private func waitForArrival(_ gate: WriteGate, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<500 {
            if await gate.writes >= 1 { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the held write never started", file: file, line: line)
    }

    // MARK: Phone reorder

    func testAPhoneReorderAnswersAppliedAfterASlowWriteAndRecordsTheOwnerKeep() async throws {
        let r = try await rig("reorder-phone", guids: ["a", "b", "c", "d"])
        let at = Date()
        let server = InMemoryLibraryServer(writerDeviceID: "mac-test")
        let applier = WiltedMacIntentApplier(
            host: r.model, ledger: WiltedMacIntentLedger(fileURL: nil, now: { at }),
            book: WiltedMacIntentOutcomeBook(fileURL: nil, now: { at }),
            transport: InMemoryLibraryTransport(deviceID: "mac-test", server: server), now: { at },
            onApplied: {})
        r.model.larderSortWriteHookForTesting = { try await Task.sleep(for: .milliseconds(4500)) }
        let moved = r.ids[3]
        let intent = try LibraryIntent(
            id: "reorder-slow", deviceID: "iphone", createdAt: at,
            action: .reorder(entryID: moved, afterEntryID: nil))

        let started = ContinuousClock.now
        try await applier.apply(intent)

        XCTAssertGreaterThan(ContinuousClock.now - started, .milliseconds(4400), "the write was held")
        let outcomes = try await InMemoryLibraryTransport(deviceID: "iphone", server: server).intentOutcomes()
        XCTAssertEqual(outcomes.map(\.disposition), [.applied], "a slow write is still applied")
        let order = try await durable(r.store)
        XCTAssertEqual(order, [r.raw[3], r.raw[0], r.raw[1], r.raw[2]])
        let decision = try await r.store.episodeDecision(for: moved)
        XCTAssertEqual(decision?.decision, .keep)
        XCTAssertEqual(decision?.source, .manual, "the owner decision equals a manual Keep")
        for other in r.ids.prefix(3) {
            let value = try await r.store.episodeDecision(for: other)
            XCTAssertNil(value, "only the moved entry records a decision")
        }
    }

    // MARK: Grouped drop under a calculated sort

    private func group(_ members: [ItemID]) -> LibraryEpisodeAssociation {
        LibraryEpisodeAssociation(
            groupID: UUID(), representativeID: members[0],
            memberIDs: members.sorted { $0.rawValue < $1.rawValue },
            associationVersion: 1, isTerminal: false)
    }

    func testDroppingAGroupedRepresentativeMovesEveryQueuedMemberAndSurvivesARefresh() async throws {
        let r = try await rig("reorder-group-drop", guids: ["a", "b", "c", "d"])
        let (a, b, c, d) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3])
        let shared = group([r.ids[1], r.ids[2]])
        r.model.episodeAssociations = [b: shared, c: shared]
        r.model.larderSort = .alphabetical
        await WiltedMacHeadless.eventually("the sort settles") { !r.model.isApplyingLarderSort }
        let gate = WriteGate()
        r.model.larderSortWriteHookForTesting = { await gate.arrive() }

        XCTAssertTrue(r.model.dropLarderEpisodes([b], before: nil), "the representative is a valid payload")
        XCTAssertEqual(r.model.larderSort, .custom, "a drop is an explicit custom order")
        XCTAssertEqual(r.model.podcastQueueIDs, [a, d, b, c], "every member moves in the optimistic order")
        await waitForArrival(gate)

        await r.model.refreshPodcastQueueState()
        XCTAssertEqual(r.model.podcastQueueIDs, [a, d, b, c], "a refresh during the held write does not revert")
        XCTAssertEqual(r.model.larderSort, .custom)

        await gate.open()
        await WiltedMacHeadless.eventually("the move settles") {
            r.model.podcastQueueIDs == [a, d, b, c] && r.model.playbackOperationStatus == nil
        }
        let order = try await durable(r.store)
        XCTAssertEqual(order, [a, d, b, c])
    }

    func testReorderLarderReportsMovedForAGroupAndHonoursAGroupedAnchor() async throws {
        let r = try await rig("reorder-group-result", guids: ["a", "b", "c", "d"])
        let (a, b, c, d) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3])
        let shared = group([r.ids[1], r.ids[2]])
        r.model.episodeAssociations = [b: shared, c: shared]

        let toTail = await r.model.reorderLarder(moving: b, after: d)
        XCTAssertEqual(toTail, .moved(try [a, d, b, c].map { try ItemID(rawValue: $0) }))

        let afterGroup = await r.model.reorderLarder(moving: a, after: b)
        XCTAssertEqual(afterGroup, .moved(try [d, b, c, a].map { try ItemID(rawValue: $0) }),
                       "an anchor group places the mover after its last queued member")
        let same = await r.model.reorderLarder(moving: a, after: c)
        XCTAssertEqual(same, .unchanged)
        let order = try await durable(r.store)
        XCTAssertEqual(order, [d, b, c, a])
    }

    // MARK: Calculated sort against a move

    func testACalculatedSortWriteHoldingAPreMoveSnapshotIsStaleAndTheMoveStands() async throws {
        let r = try await rig("reorder-stale-sort", guids: ["d", "c", "b", "a"])
        let (d, c, b, a) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3])
        let snapshot = r.ids
        let gate = WriteGate()
        r.model.larderSortWriteHookForTesting = { await gate.arrive() }
        r.model.larderSort = .alphabetical
        await waitForArrival(gate)
        XCTAssertEqual(r.model.podcastQueueIDs, [a, b, c, d], "the sort shows at once")

        let result = await r.model.reorderLarder(moving: c, after: nil)
        XCTAssertEqual(result, .moved(try [c, d, b, a].map { try ItemID(rawValue: $0) }))
        let playback = try XCTUnwrap(r.model.playback)
        let stale = try await playback.replacePodcastQueueOrder(expected: snapshot, ordered: Array(snapshot.reversed()))
        XCTAssertEqual(stale, .notApplicable(.stale), "a snapshot taken before the move is refused")

        await gate.open()
        await WiltedMacHeadless.eventually("the held sort write ends") { !r.model.isApplyingLarderSort }
        let order = try await durable(r.store)
        XCTAssertEqual(order, [c, d, b, a], "the held sort write did not undo the move")
        XCTAssertEqual(r.model.podcastQueueIDs, [c, d, b, a])
        XCTAssertEqual(r.model.larderSort, .custom)
    }

    func testAStaleSortReSortsOnceFromTheFreshDurableQueue() async throws {
        let r = try await rig("reorder-resort", guids: ["d", "c", "b", "a"])
        let (d, c, b, a) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3])
        let gate = WriteGate()
        r.model.larderSortWriteHookForTesting = { await gate.arrive() }
        r.model.larderSort = .alphabetical
        await waitForArrival(gate)
        // Another writer reorders the durable queue behind the model's back.
        _ = try await r.store.movePodcastQueueEntries([r.ids[1]], afterAny: nil)
        let behind = try await durable(r.store)
        XCTAssertEqual(behind, [c, d, b, a])

        await gate.open()
        await WiltedMacHeadless.eventually("the sort settles") { !r.model.isApplyingLarderSort }
        let order = try await durable(r.store)
        XCTAssertEqual(order, [a, b, c, d], "the sort is applied from fresh state, once")
        XCTAssertEqual(r.model.podcastQueueIDs, [a, b, c, d])
        XCTAssertEqual(r.model.larderSort, .alphabetical)
    }

    // MARK: Concurrent changes

    func testAnEpisodeAddedDuringAHeldMoveAndHiddenEntriesKeepTheirPlaces() async throws {
        let r = try await rig("reorder-concurrent", guids: ["a", "b", "c", "d"])
        let (a, b, c, d) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3])
        let gate = WriteGate()
        r.model.larderSortWriteHookForTesting = { await gate.arrive() }
        r.model.hiddenEpisodeIDs = [b]

        let move = Task { await r.model.reorderLarder(moving: d, after: nil) }
        await waitForArrival(gate)
        let added = try await saveEpisode("e", in: r.store)
        try await r.store.addPodcastQueueEpisode(added)
        await gate.open()
        let result = await move.value

        let expected = [d, a, b, c, added.rawValue]
        XCTAssertEqual(result, .moved(try expected.map { try ItemID(rawValue: $0) }),
                       "the late addition and the hidden entry keep their places")
        let reopened = try LocalLibraryStore(url: r.storeURL)
        let order = try await durable(reopened)
        XCTAssertEqual(order, expected, "after reopen the order equals the moved order")
    }

    // MARK: Refusals

    func testAMoveWhoseAnchorVanishedIsRefusedAndRestoresSortOrderAndPlaylists() async throws {
        let r = try await rig("reorder-anchor-gone", guids: ["a", "b", "c", "d"])
        r.model.larderSort = .alphabetical
        await WiltedMacHeadless.eventually("the sort settles") { !r.model.isApplyingLarderSort }
        let playlist = try await r.store.createPlaylist(name: "Mine", kind: .manual)
        for id in r.raw.prefix(3).reversed() {
            try await r.store.addPlaylistEntry(playlistID: playlist.id, entryID: id)
        }
        let playlistBefore = try await r.store.playlistEntryIDs(playlistID: playlist.id)
        try await r.store.removePodcastQueueEpisode(r.ids[2])
        let before = try await durable(r.store)
        XCTAssertEqual(before, [r.raw[0], r.raw[1], r.raw[3]])

        let result = await r.model.reorderLarder(moving: r.raw[0], after: r.raw[2])

        XCTAssertEqual(result, .notApplicable(.anchorNotQueued))
        let after = try await durable(r.store)
        XCTAssertEqual(after, before, "the durable order equals its prior order")
        XCTAssertEqual(r.model.larderSort, .alphabetical, "the prior sort is restored")
        XCTAssertEqual(r.model.podcastQueueIDs, before, "the list shows the durable order")
        XCTAssertEqual(r.model.playbackOperationStatus, "The Larder changed; nothing was moved.")
        let playlistAfter = try await r.store.playlistEntryIDs(playlistID: playlist.id)
        XCTAssertEqual(playlistAfter, playlistBefore, "each playlist's order equals its prior order")
    }

    func testMovingTheCurrentEpisodeIsRefusedWithoutWritingCurrentEpisodeID() async throws {
        let r = try await rig("reorder-current", guids: ["a", "b", "c"])
        try await r.store.replacePodcastQueue(try PodcastQueueState(
            episodeIDs: r.ids, currentEpisodeID: r.ids[1]))
        await r.model.refreshPodcastQueueState()

        let result = await r.model.reorderLarder(moving: r.raw[1], after: nil)

        XCTAssertEqual(result, .notApplicable(.currentEpisode))
        let state = try await r.store.podcastQueueState()
        XCTAssertEqual(state.currentEpisodeID, r.ids[1])
        XCTAssertEqual(state.episodeIDs, r.ids)
    }

    // MARK: Keyboard and VoiceOver

    func testMovingByAnOffsetAnchorsOnTheVisibleNeighbourSkippingHiddenEntries() async throws {
        let r = try await rig("reorder-offset", guids: ["a", "b", "c", "d"])
        let (a, b, c, d) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3])
        r.model.hiddenEpisodeIDs = [b]

        r.model.moveLarderEpisode(a, by: 1)
        await WiltedMacHeadless.eventually("the move settles") { r.model.playbackOperationStatus == nil }
        let first = try await durable(r.store)
        XCTAssertEqual(first, [b, c, a, d], "later passes the next visible row, leaving the hidden one in place")

        r.model.moveLarderEpisode(d, by: -1)
        await WiltedMacHeadless.eventually("the second move settles") {
            r.model.playbackOperationStatus == nil && r.model.podcastQueueIDs == [b, c, d, a]
        }
        let second = try await durable(r.store)
        XCTAssertEqual(second, [b, c, d, a])
    }

    // MARK: Failures and overlapping moves

    private final class HookCalls: @unchecked Sendable {
        var count = 0
    }

    func testAThrownStoreErrorOnAPhoneReorderPublishesFailedNotNotApplicable() async throws {
        let r = try await rig("reorder-phone-failed", guids: ["a", "b", "c", "d"])
        struct SaveFailed: Error {}
        r.model.larderSortWriteHookForTesting = { throw SaveFailed() }

        let outcome = await r.model.reorderQueueEntry(r.ids[3], after: nil)

        XCTAssertEqual(outcome, .failed, "a store error is not a queue precondition failing")
        XCTAssertEqual(r.model.podcastQueueIDs, r.raw, "the list shows the durable order again")
        let stale = await r.model.reorderQueueEntry(r.ids[0], after: nil)
        XCTAssertEqual(stale, .failed)
    }

    func testAnAnchorThatVanishedOnAPhoneReorderIsNotApplicable() async throws {
        let r = try await rig("reorder-phone-gone", guids: ["a", "b", "c"])
        try await r.store.removePodcastQueueEpisode(r.ids[2])

        let outcome = await r.model.reorderQueueEntry(r.ids[0], after: r.ids[2])

        XCTAssertEqual(outcome, .result(.notApplicable(.anchorNotQueued)))
    }

    func testTwoOverlappingFailedMovesRestoreTheOriginalCalculatedSort() async throws {
        let r = try await rig("reorder-overlap-fail", guids: ["a", "b", "c", "d"])
        r.model.larderSort = .alphabetical
        await WiltedMacHeadless.eventually("the sort settles") { !r.model.isApplyingLarderSort }
        let before = r.model.podcastQueueIDs
        struct SaveFailed: Error {}
        r.model.larderSortWriteHookForTesting = { throw SaveFailed() }

        let first = r.model.beginLarderReorder(moving: r.raw[3], after: nil)
        let second = r.model.beginLarderReorder(moving: r.raw[2], after: nil)
        XCTAssertEqual(r.model.larderSort, .custom)
        let one = await r.model.finishLarderReorder(first)
        XCTAssertEqual(one, .failed)
        XCTAssertEqual(r.model.larderSort, .custom, "one move is still in flight")
        let two = await r.model.finishLarderReorder(second)
        XCTAssertEqual(two, .failed)

        XCTAssertEqual(r.model.larderSort, .alphabetical, "the sort from before both moves is restored")
        XCTAssertEqual(r.model.podcastQueueIDs, before)
        let order = try await durable(r.store)
        XCTAssertEqual(order, before)
    }

    func testASortChosenDuringAFailingMoveIsNotOverwrittenByTheBaseline() async throws {
        let r = try await rig("reorder-sort-during-fail", guids: ["a", "b", "c", "d"])
        r.model.larderSort = .alphabetical
        await WiltedMacHeadless.eventually("the sort settles") { !r.model.isApplyingLarderSort }
        struct SaveFailed: Error {}

        let ticket = r.model.beginLarderReorder(moving: r.raw[3], after: nil)
        // The listener picks another sort while the move is in flight; its own write succeeds.
        r.model.larderSort = .oldest
        await WiltedMacHeadless.eventually("the new sort settles") { !r.model.isApplyingLarderSort }
        r.model.larderSortWriteHookForTesting = { throw SaveFailed() }
        let outcome = await r.model.finishLarderReorder(ticket)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(r.model.larderSort, .oldest, "the listener's newer sort stands")
    }

    func testARefreshDuringARejectedMoveKeepsTheNewerGapAndDownload() async throws {
        let r = try await rig("visible-gap-download", guids: ["a", "b", "c", "d"])
        let (a,b,c,d) = (r.raw[0],r.raw[1],r.raw[2],r.raw[3])
        let first = r.model.beginLarderReorder(moving: d, after: nil)
        let newer = r.model.beginLarderReorder(moving: c, after: nil)
        let index = try XCTUnwrap(r.model.episodes.firstIndex { $0.id == b })
        r.model.episodes[index].downloadState = .completed
        await r.model.refreshPodcastQueueState()
        _ = await r.model.finishLarderReorder(newer)
        struct Refused: Error {}
        r.model.larderSortWriteHookForTesting = { throw Refused() }
        let answer = await r.model.finishLarderReorder(first)
        XCTAssertEqual(answer, .failed)
        let order = try await durable(r.store)
        XCTAssertEqual(order, [c, a, b, d])
        XCTAssertEqual(r.model.podcastQueueIDs, order)
        XCTAssertEqual(r.model.episodes[index].downloadState, .completed)
    }

    func testAMixedSuccessAndFailureSettlesCustomWithTheDurableOrder() async throws {
        let r = try await rig("reorder-overlap-mixed", guids: ["a", "b", "c", "d"])
        let (a, b, c, d) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3])
        r.model.larderSort = .alphabetical
        await WiltedMacHeadless.eventually("the sort settles") { !r.model.isApplyingLarderSort }
        struct SaveFailed: Error {}
        let calls = HookCalls()
        r.model.larderSortWriteHookForTesting = {
            calls.count += 1
            if calls.count == 1 { throw SaveFailed() }
        }

        let first = r.model.beginLarderReorder(moving: d, after: nil)
        let second = r.model.beginLarderReorder(moving: c, after: nil)
        let one = await r.model.finishLarderReorder(first)
        XCTAssertEqual(one, .failed)
        let two = await r.model.finishLarderReorder(second)
        XCTAssertEqual(two, .result(.moved(try [c, a, b, d].map { try ItemID(rawValue: $0) })))

        XCTAssertEqual(r.model.larderSort, .custom, "a landed move keeps the custom order")
        XCTAssertEqual(r.model.podcastQueueIDs, [c, a, b, d])
        let order = try await durable(r.store)
        XCTAssertEqual(order, [c, a, b, d])
    }

    func testDroppingAGroupedMoverAfterAGroupedAnchorLandsEveryMemberAfterTheAnchorsLastMember() async throws {
        let r = try await rig("reorder-drop-grouped", guids: ["a", "b", "c", "d", "e", "f"])
        let (a, b, c, d, e, f) = (r.raw[0], r.raw[1], r.raw[2], r.raw[3], r.raw[4], r.raw[5])
        let anchorGroup = group([r.ids[1], r.ids[2]])
        let moverGroup = group([r.ids[0], r.ids[4]])
        r.model.episodeAssociations = [b: anchorGroup, c: anchorGroup, a: moverGroup, e: moverGroup]

        XCTAssertTrue(r.model.dropLarderEpisodes([a], before: d), "the mover's representative drops on a row")
        await WiltedMacHeadless.eventually("the move settles") {
            r.model.podcastQueueIDs == [b, c, a, e, d, f] && r.model.playbackOperationStatus == nil
        }
        let order = try await durable(r.store)
        XCTAssertEqual(order, [b, c, a, e, d, f], "both mover members follow the anchor group's last member")
        XCTAssertEqual(r.model.larderSort, .custom)
    }
}
