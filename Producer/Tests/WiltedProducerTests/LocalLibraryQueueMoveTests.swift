import Foundation
import SwiftData
import XCTest
import WiltedDomain
@testable import WiltedProducer

final class LocalLibraryQueueMoveTests: XCTestCase {
    private func makeStore(_ name: String = #function) throws -> (LocalLibraryStore, URL, URL) {
        let directory = OwnedTestTemp.root.appendingPathComponent("wilted-queue-moves-\(name)-\(UUID().uuidString)")
        let url = directory.appendingPathComponent("library.sqlite")
        return (try LocalLibraryStore(url: url), url, directory)
    }

    private func id(_ raw: String) throws -> ItemID {
        try ItemID(rawValue: raw)
    }

    private func readOnlyContextFactory(at url: URL) -> (@Sendable () throws -> ModelContext) {
        {
            let schema = Schema(versionedSchema: LocalLibraryCurrentSchema.self)
            let configuration = ModelConfiguration(
                "queue-moves-readonly",
                schema: schema,
                url: url,
                allowsSave: false,
                cloudKitDatabase: .none
            )
            let container = try ModelContainer(for: schema, configurations: [configuration])
            return ModelContext(container)
        }
    }

    func testAppendedEntryAfterCallersViewKeepsItsPositionWhenAnotherEntryMoves() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let a = try id("ep-a")
        let b = try id("ep-b")
        let c = try id("ep-c")
        let appended = try id("ep-appended")

        for item in [a, b, c] {
            try await store.addPodcastQueueEpisode(item)
        }
        // Concurrent admission appends `appended` after the caller observed `[a, b, c]`.
        try await store.addPodcastQueueEpisode(appended)

        let movedAfterFirst = try await store.movePodcastQueueEntries([c], afterAny: [a])
        XCTAssertEqual(movedAfterFirst, .moved([a, c, b, appended]))
        let stateAfterFirst = try await store.podcastQueueState()
        XCTAssertEqual(stateAfterFirst.episodeIDs, [a, c, b, appended])

        // Moving `a` to the tail of the caller's `[a, c, b]` view (`afterAny: [b]`) still keeps `appended` last.
        let movedToCallersTail = try await store.movePodcastQueueEntries([a], afterAny: [b])
        XCTAssertEqual(movedToCallersTail, .moved([c, b, a, appended]))

        let reopened = try LocalLibraryStore(url: url)
        let reopenedState = try await reopened.podcastQueueState()
        XCTAssertEqual(reopenedState.episodeIDs, [c, b, a, appended])
    }

    func testPartiallyQueuedMoverGroupAndMultiMemberAnchorPlaceAfterLastQueuedAnchorAndSurviveReopen() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let lead = try id("lead")
        let moverUnqueued = try id("mover-unqueued")
        let moverQueued = try id("mover-queued")
        let anchorFirst = try id("anchor-1")
        let betweenAnchors = try id("between-anchors")
        let anchorLast = try id("anchor-2")
        let anchorUnqueued = try id("anchor-unqueued")
        let tail = try id("tail")

        for item in [lead, moverQueued, anchorFirst, betweenAnchors, anchorLast, tail] {
            try await store.addPodcastQueueEpisode(item)
        }

        // Two-member mover group with only `moverQueued` queued; three-member anchor group with two queued.
        let result = try await store.movePodcastQueueEntries(
            [moverUnqueued, moverQueued],
            afterAny: [anchorLast, anchorUnqueued, anchorFirst]
        )
        let expectedOrder = [lead, anchorFirst, betweenAnchors, anchorLast, moverQueued, tail]
        XCTAssertEqual(result, .moved(expectedOrder))

        let liveState = try await store.podcastQueueState()
        XCTAssertEqual(liveState.episodeIDs, expectedOrder)

        let reopened = try LocalLibraryStore(url: url)
        let reopenedState = try await reopened.podcastQueueState()
        XCTAssertEqual(reopenedState.episodeIDs, expectedOrder)
    }

    func testMultiMemberMoverKeepsDurableRelativeOrderAndHeadInsertionPlacesFirst() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let a = try id("ep-a")
        let m2 = try id("mover-2")
        let b = try id("ep-b")
        let m1 = try id("mover-1")
        let c = try id("ep-c")

        for item in [a, m2, b, m1, c] {
            try await store.addPodcastQueueEpisode(item)
        }

        // Regardless of the caller's `[m1, m2]` order, queued movers keep their durable `[m2, m1]` order.
        let movedFirst = try await store.movePodcastQueueEntries([m1, m2], afterAny: nil)
        XCTAssertEqual(movedFirst, .moved([m2, m1, a, b, c]))

        // Repeating the same placement is `.unchanged`.
        let unchanged = try await store.movePodcastQueueEntries([m1, m2], afterAny: nil)
        XCTAssertEqual(unchanged, .unchanged)

        let reopened = try LocalLibraryStore(url: url)
        let reopenedOrder = try await reopened.podcastQueueState().episodeIDs
        XCTAssertEqual(reopenedOrder, [m2, m1, a, b, c])
    }

    func testHiddenEntriesAndCurrentEpisodeKeepExpectedOrderAndRefusalsWriteNothing() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let hiddenHead = try id("hidden-head")
        let visibleA = try id("visible-a")
        let current = try id("playing-now")
        let hiddenMid = try id("hidden-mid")
        let visibleB = try id("visible-b")
        let unqueued = try id("unqueued")

        let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
        for (offset, item) in [hiddenHead, visibleA, current, hiddenMid, visibleB].enumerated() {
            try await store.addPodcastQueueEpisode(
                item,
                addedAt: Timestamp(baseTime.addingTimeInterval(TimeInterval(offset * 10)))
            )
        }
        try await store.setCurrentPodcastQueueEpisode(current)
        let originalAddedDates = Dictionary(
            uniqueKeysWithValues: try await store.queue().map { ($0.episodeID, $0.addedAt) }
        )

        // Moving `visibleB` before everything (`afterAny: nil`) shifts `current` without changing `currentEpisodeID`,
        // while `hiddenHead` and `hiddenMid` retain their relative positions.
        let movedToFront = try await store.movePodcastQueueEntries([visibleB], afterAny: nil)
        let expectedAfterFront = [visibleB, hiddenHead, visibleA, current, hiddenMid]
        XCTAssertEqual(movedToFront, .moved(expectedAfterFront))
        let stateAfterFront = try await store.podcastQueueState()
        XCTAssertEqual(stateAfterFront.episodeIDs, expectedAfterFront)
        XCTAssertEqual(stateAfterFront.currentEpisodeID, current)

        // Moving `visibleA` after `current` places it directly after `current`, before `hiddenMid`.
        let movedAfterCurrent = try await store.movePodcastQueueEntries([visibleA], afterAny: [current])
        let expectedAfterCurrent = [visibleB, hiddenHead, current, visibleA, hiddenMid]
        XCTAssertEqual(movedAfterCurrent, .moved(expectedAfterCurrent))

        // Refusal cases must write nothing (verified against a read-only ModelContext and by re-reading state).
        let readOnly = readOnlyContextFactory(at: url)
        let refusedCurrent = try await store.stagePodcastQueueEntriesMove(
            [unqueued, current],
            afterAny: [visibleB],
            contextFactory: readOnly
        )
        XCTAssertEqual(refusedCurrent, .notApplicable(.currentEpisode))

        let refusedUnqueuedMover = try await store.stagePodcastQueueEntriesMove(
            [unqueued],
            afterAny: nil,
            contextFactory: readOnly
        )
        XCTAssertEqual(refusedUnqueuedMover, .notApplicable(.notQueued))

        let refusedEmptyMover = try await store.stagePodcastQueueEntriesMove(
            [],
            afterAny: nil,
            contextFactory: readOnly
        )
        XCTAssertEqual(refusedEmptyMover, .notApplicable(.notQueued))

        let refusedUnqueuedAnchor = try await store.stagePodcastQueueEntriesMove(
            [visibleA],
            afterAny: [unqueued],
            contextFactory: readOnly
        )
        XCTAssertEqual(refusedUnqueuedAnchor, .notApplicable(.anchorNotQueued))

        let refusedEmptyAnchor = try await store.stagePodcastQueueEntriesMove(
            [visibleA],
            afterAny: [],
            contextFactory: readOnly
        )
        XCTAssertEqual(refusedEmptyAnchor, .notApplicable(.anchorNotQueued))

        let refusedOverlap = try await store.stagePodcastQueueEntriesMove(
            [visibleA],
            afterAny: [visibleB, visibleA],
            contextFactory: readOnly
        )
        XCTAssertEqual(refusedOverlap, .notApplicable(.anchorIsMover))

        let unchangedOnReadOnly = try await store.stagePodcastQueueEntriesMove(
            [visibleA],
            afterAny: [current],
            contextFactory: readOnly
        )
        XCTAssertEqual(unchangedOnReadOnly, .unchanged)

        let reopened = try LocalLibraryStore(url: url)
        let reopenedState = try await reopened.podcastQueueState()
        XCTAssertEqual(reopenedState.episodeIDs, expectedAfterCurrent)
        XCTAssertEqual(reopenedState.currentEpisodeID, current)

        let reopenedEntries = try await reopened.queue()
        XCTAssertEqual(reopenedEntries.map(\.position), Array(0..<expectedAfterCurrent.count))
        for entry in reopenedEntries {
            XCTAssertEqual(entry.addedAt, originalAddedDates[entry.episodeID])
        }
    }

    func testReplacePodcastQueueOrderCommitsMatchingPermutationAndStaleWritesNothing() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let a = try id("ep-a")
        let b = try id("ep-b")
        let c = try id("ep-c")
        let d = try id("ep-d")

        for item in [a, b, c] {
            try await store.addPodcastQueueEpisode(item)
        }
        try await store.setCurrentPodcastQueueEpisode(b)

        // Matching expected order commits the permutation while keeping `currentEpisodeID == b`.
        let replaced = try await store.replacePodcastQueueOrder(
            expected: [a, b, c],
            ordered: [c, a, b]
        )
        XCTAssertEqual(replaced, .moved([c, a, b]))
        let afterReplace = try await store.podcastQueueState()
        XCTAssertEqual(afterReplace.episodeIDs, [c, a, b])
        XCTAssertEqual(afterReplace.currentEpisodeID, b)

        // Unchanged permutation writes nothing.
        let readOnly = readOnlyContextFactory(at: url)
        let unchanged = try await store.stagePodcastQueueOrderReplacement(
            expected: [c, a, b],
            ordered: [c, a, b],
            contextFactory: readOnly
        )
        XCTAssertEqual(unchanged, .unchanged)

        // Concurrent addition makes the old `[c, a, b]` view stale; it returns `.notApplicable(.stale)` and writes nothing.
        try await store.addPodcastQueueEpisode(d)
        let staleAfterAppend = try await store.stagePodcastQueueOrderReplacement(
            expected: [c, a, b],
            ordered: [b, a, c],
            contextFactory: readOnly
        )
        XCTAssertEqual(staleAfterAppend, .notApplicable(.stale))
        let publicStale = try await store.replacePodcastQueueOrder(
            expected: [c, a, b],
            ordered: [b, a, c]
        )
        XCTAssertEqual(publicStale, .notApplicable(.stale))

        // Stale expected order with equal membership also returns `.notApplicable(.stale)` without writing.
        let staleOrder = try await store.stagePodcastQueueOrderReplacement(
            expected: [a, c, b, d],
            ordered: [d, c, b, a],
            contextFactory: readOnly
        )
        XCTAssertEqual(staleOrder, .notApplicable(.stale))

        // Non-permutations are rejected as invalid arguments without writing.
        do {
            _ = try await store.replacePodcastQueueOrder(expected: [c, a, b, d], ordered: [c, a, b])
            XCTFail("expected non-permutation to throw")
        } catch {}
        do {
            _ = try await store.replacePodcastQueueOrder(expected: [c, a, b, d], ordered: [c, a, b, b])
            XCTFail("expected duplicate IDs to throw")
        } catch {}

        let reopened = try LocalLibraryStore(url: url)
        let reopenedState = try await reopened.podcastQueueState()
        XCTAssertEqual(reopenedState.episodeIDs, [c, a, b, d])
        XCTAssertEqual(reopenedState.currentEpisodeID, b)
    }

    @MainActor
    func testPlaybackControllerPassThroughsForwardQueueMovesAndOrderReplacement() async throws {
        let (store, url, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let a = try id("ctrl-a")
        let b = try id("ctrl-b")
        let c = try id("ctrl-c")
        for item in [a, b, c] {
            try await store.addPodcastQueueEpisode(item)
        }
        try await store.setCurrentPodcastQueueEpisode(a)

        let controller = PlaybackController(
            store: store,
            backend: PlaybackControllerTests.FakeBackend(),
            deviceID: "test-mac"
        )
        let moved = try await controller.movePodcastQueueEntries([c], afterAny: [a])
        XCTAssertEqual(moved, .moved([a, c, b]))

        let stale = try await controller.replacePodcastQueueOrder(
            expected: [a, b, c],
            ordered: [c, b, a]
        )
        XCTAssertEqual(stale, .notApplicable(.stale))

        let replaced = try await controller.replacePodcastQueueOrder(
            expected: [a, c, b],
            ordered: [b, a, c]
        )
        XCTAssertEqual(replaced, .moved([b, a, c]))

        let reopened = try LocalLibraryStore(url: url)
        let reopenedState = try await reopened.podcastQueueState()
        XCTAssertEqual(reopenedState.episodeIDs, [b, a, c])
        XCTAssertEqual(reopenedState.currentEpisodeID, a)
    }
}
