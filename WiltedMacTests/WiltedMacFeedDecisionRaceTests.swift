import AppKit
import Foundation
import SwiftUI
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacFeedDecisionRaceTests: XCTestCase {
    func testKeptPlayOwnsOneTargetAndMovesOnlyAfterSuccess() async throws {
        let (model, backend, episode) = makePlaybackCommandModel()
        addTeardownBlock { await model.close() }
        await loadPausedThroughOwner(model, episode)
        model.podcastQueueIDs = [episode.id]
        model.selectedNavigation = .feeds
        let receipt = WiltedMacNavigationState.Receipt(episode)
        model.navigationState.kept = [receipt]
        XCTAssertEqual(model.keptRows.map(\.id), [receipt])
        model.playKept(receipt)
        model.playKept(receipt)
        await model.waitForPlaybackOperationForTesting()
        XCTAssertTrue(backend.isPlaying)
        XCTAssertEqual(model.playback?.itemID?.rawValue, episode.id)
        _ = await WiltedMacHeadless.eventually("confirmed start opens Larder", timeout: .seconds(1)) {
            model.selectedNavigation == .larder
        }
        XCTAssertTrue(model.queueUI.returnToFeeds)
        model.selectedNavigation = .feeds
        XCTAssertFalse(model.queueUI.returnToFeeds)
        XCTAssertEqual(model.keptRows.map(\.id), [receipt])
    }

    func testLinkedReceiptRevealsTheRepresentativeWithoutPlayingAnotherSource() async throws {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        let first = try ItemID(rawValue: "original"), other = try ItemID(rawValue: "backing")
        model.episodes = [first, other].map {
            WiltedMacEpisode(id: $0.rawValue, title: "Coastal paths", feedTitle: "Field notes",
                summary: "", artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
                durationSeconds: 600, playbackSeconds: 0, downloadState: .completed,
                preparationState: .prepared(summary: "Ready"))
        }
        let receipt = WiltedMacNavigationState.Receipt(model.episodes[0])
        model.navigationState.kept = [receipt]
        model.podcastQueueIDs = [first.rawValue]
        model.selectedNavigation = .feeds
        XCTAssertEqual(model.keptRows.map(\.id), [receipt])
        let linked = LibraryEpisodeAssociation(groupID: UUID(), representativeID: first,
            memberIDs: [other, first], associationVersion: 1, isTerminal: false)
        XCTAssertTrue(linked.isSupported)
        model.episodeAssociations = [first.rawValue: linked, other.rawValue: linked]
        model.podcastQueueIDs = [other.rawValue]
        let generation = model.playbackCommands.generation
        let phases: [(WiltedMacEpisodeDownloadState, WiltedMacEpisodePreparationState)] = [
            (.notDownloaded, .notPrepared), (.completed, .notPrepared), (.completed, .failed("Old failure")),
            (.queued, .notPrepared), (.completed, .prepared(summary: "Ready"))
        ]
        for (download, preparation) in phases {
            model.episodes[0].downloadState = download
            model.episodes[0].preparationState = preparation
            for loaded in [false, true] {
                model.selectedNavigation = .feeds
                model.isPodcastPlayback = loaded
                model.currentPodcastEpisodeID = loaded ? other.rawValue : nil
                let episode = try XCTUnwrap(model.keptRows.first?.episode)
                let row = WiltedMacWorkRow(model: model, episode: episode, receipt: receipt)
                XCTAssertFalse(try XCTUnwrap(model.keptRows.first).failed)
                let bitmap = try WiltedMacHeadless.render(
                    row.padding(12).background(WiltedTheme.color(.page, scheme: .light)),
                    size: CGSize(width: 420, height: 180), scale: 2)
                let words = try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true).map(\.text)
                if download == .notDownloaded {
                    let image = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                              uniformTypeIdentifier: "public.png")
                    image.name = loaded ? "linked-raw-player" : "linked-raw-larder"
                    image.lifetime = .keepAlways
                    add(image)
                }
                XCTAssertTrue(words.joined(separator: " ").contains("Linked episode"), "\(words)")
                XCTAssertFalse(words.contains { ["Retry", "Cancel", "More", "Download", "Prepare"].contains($0) })
                model.retryKeptPreparation(episode)
                XCTAssertTrue(model.podcastPreparationTasks.isEmpty)
                XCTAssertTrue(words.contains { $0.contains(loaded ? "Show player" : "In Larder") }, "\(words)")
                XCTAssertFalse(words.contains("Play"))
                model.playKept(receipt)
                XCTAssertEqual(model.selectedNavigation, .feeds)
                model.showLinkedKept(receipt)
                XCTAssertEqual(model.selectedNavigation, .larder)
                XCTAssertEqual(model.playbackCommands.generation, generation)
                XCTAssertEqual(model.podcastQueueIDs, [other.rawValue])
                XCTAssertTrue(model.queueUI.returnToFeeds)
                if !loaded {
                    XCTAssertEqual(model.navigationState.queueFocus, first.rawValue)
                    XCTAssertEqual(model.queuePresentation.readyIDs, [first.rawValue])
                    XCTAssertNil(model.larderFilter)
                }
            }
        }
    }

    func testDecisionCommitsWhileAnUnrelatedLedgerWriterIsHeld() async throws {
        let gate = BootstrapGate()
        let fixture = try await makeRaceFixture(count: 1)
        addTeardownBlock { await fixture.model.close() }
        addTeardownBlock { await gate.release() }
        let unrelatedToken = UUID()
        fixture.model.subscriptionWriteTasks[unrelatedToken] = Task { await gate.hold() }
        await gate.waitUntilHeld()

        let episodeID = fixture.episodes[0].id
        let decision = Task { @MainActor in
            fixture.model.keepEpisode(fixture.episodes[0])
            while true {
                guard let durable = try? await fixture.store.podcastQueueState() else { return false }
                if durable.episodeIDs.map(\.rawValue) == [episodeID] { return true }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        let completedBeforeUnrelatedRelease = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await decision.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                return false
            }
            let result = await group.next() ?? false
            await gate.release()
            group.cancelAll()
            return result
        }
        XCTAssertTrue(completedBeforeUnrelatedRelease)
        await waitForFeedDecisionWriters(fixture.model)
    }

    func testBulkSkipWithdrawsOnlyItsCapturedPreparationRequests() async throws {
        let gate = BootstrapGate()
        let fixture = try await makeRaceFixture(count: 3)
        addTeardownBlock { await fixture.model.close() }
        addTeardownBlock { await gate.release() }
        let selected = Array(fixture.episodes.prefix(2))
        let retained = fixture.episodes[2]
        fixture.model.preparationRequestSequences = [selected[0].id: 1, selected[1].id: 2, retained.id: 3]
        fixture.model.feedDecisionBeforeCommitForTesting = { await gate.hold() }

        fixture.model.decideFeedEpisodes(.skip, episodes: selected)
        XCTAssertEqual(fixture.model.feedsEpisodes.map(\.id), [retained.id], "bulk Skip hides only its captured rows")
        await gate.waitUntilHeld()
        XCTAssertEqual(fixture.model.feedsEpisodes.map(\.id), [retained.id])
        XCTAssertNil(fixture.model.preparationRequestSequences[selected[0].id])
        XCTAssertNil(fixture.model.preparationRequestSequences[selected[1].id])
        XCTAssertEqual(fixture.model.preparationRequestSequences[retained.id], 3)

        await gate.release()
        await waitForFeedDecisionWriters(fixture.model)
        for index in 0..<2 {
            let removal = try await fixture.store.removalKind(for: fixture.itemIDs[index])
            XCTAssertEqual(removal, .retired)
        }
    }

    func testSkipHidesBeforeCommitAndAStaleReloadCannotReshowThePendingRow() async throws {
        let gate = BootstrapGate()
        let fixture = try await makeRaceFixture(count: 2)
        addTeardownBlock { await fixture.model.close() }
        addTeardownBlock { await gate.release() }
        let skipped = fixture.episodes[0]
        let retained = fixture.episodes[1]
        let stale = try await fixture.model.loadLibrary(from: fixture.store)
        fixture.model.feedDecisionBeforeCommitForTesting = { await gate.hold() }

        fixture.model.skipFeedEpisode(skipped)
        XCTAssertEqual(fixture.model.feedsEpisodes.map(\.id), [retained.id], "Skip answers in the same turn")
        XCTAssertNil(fixture.model.episodes.first { $0.id == skipped.id }?.retiredAt)
        fixture.model.skipFeedEpisode(skipped)
        XCTAssertEqual(fixture.model.subscriptionWriteTasks.count, 1)
        await gate.waitUntilHeld()
        let removalBeforeCommit = try await fixture.store.removalKind(for: fixture.itemIDs[0])
        XCTAssertNil(removalBeforeCommit)
        XCTAssertTrue(fixture.model.applyEpisodes(stale.episodes), "the old read is still admissible before commit")
        XCTAssertEqual(fixture.model.feedsEpisodes.map(\.id), [retained.id], "pending projection survives the reload")
        XCTAssertEqual(fixture.model.podcastQueueIDs, [])

        await gate.release()
        await waitForFeedDecisionWriters(fixture.model)
        XCTAssertTrue(fixture.model.pendingFeedDecisionIDs.isEmpty)
        XCTAssertEqual(fixture.model.feedsEpisodes.map(\.id), [retained.id])
        let removalAfterCommit = try await fixture.store.removalKind(for: fixture.itemIDs[0])
        XCTAssertEqual(removalAfterCommit, .retired)
    }

    func testSavingReceiptHasNoActionsAndFailureRestoresExactDecision() async throws {
        let f = try await makeRaceFixture(count: 3)
        let model = f.model
        let gate = RaceFirstDurableGate()
        addTeardownBlock { await model.close() }
        addTeardownBlock { await gate.release() }
        let first = f.episodes[0], next = f.episodes[1]
        model.selectedNavigation = .feeds
        model.navigationState.lastFeedFocus = next.id
        model.navigationState.selectedFeedEpisodeIDs = [first.id]
        model.feedDecisionBeforeCommitForTesting = {
            await gate.holdFirstOnly()
            throw CocoaError(.fileWriteUnknown)
        }
        model.keepEpisode(first)
        model.keepEpisode(first)
        await gate.waitUntilHeld()
        XCTAssertEqual(model.keptRows.map(\.saving), [true])
        XCTAssertFalse(model.feedsEpisodeCandidates.contains { $0.id == first.id })
        XCTAssertTrue(model.podcastQueueIDs.isEmpty)
        model.playKept(.init(first))
        XCTAssertNil(model.playbackCommands.pending)
        await gate.release()
        await waitForFeedDecisionWriters(model)
        XCTAssertTrue(model.keptRows.isEmpty)
        XCTAssertTrue(model.feedsEpisodeCandidates.contains { $0.id == first.id })
        XCTAssertEqual(model.queueUI.attempts[.init(first)], true)
        XCTAssertEqual(model.navigationState.selectedFeedEpisodeIDs, [first.id])
        model.feedDecisionBeforeCommitForTesting = nil
        model.keepEpisode(first)
        await waitForFeedDecisionWriters(model)
        XCTAssertEqual(model.keptRows.map(\.id), [.init(first)])
        XCTAssertEqual(model.keptRows.map(\.saving), [false])
        XCTAssertEqual(model.navigationState.lastFeedFocus, next.id)
        XCTAssertEqual(model.selectedNavigation, .feeds)
        XCTAssertNil(model.playback?.itemID)
        model.navigationState.kept = []
        XCTAssertEqual(model.podcastQueueIDs, [first.id])
    }

    private func makeRaceFixture(count: Int) async throws -> RaceFixture {
        let directory = wiltedTemporaryDirectory("feed-decision-race")
        let createdAt = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let feedURL = URL(string: "https://feeds.example.test/feed-decision-race.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let itemIDs = try (0..<count).map { index in
            try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "race-\(index)",
                enclosureURL: URL(string: "https://media.example.test/race-\(index).mp3")!
            )
        }
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Race feed", createdAt: createdAt
                ))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: createdAt))
                for (index, itemID) in itemIDs.enumerated() {
                    try await store.save(episode: try PodcastEpisode(
                        itemID: itemID, feedID: feedID, feedURL: feedURL, rssGUID: "race-\(index)",
                        title: "Race \(index)", publishedTime: createdAt,
                        enclosureURL: URL(string: "https://media.example.test/race-\(index).mp3")!,
                        enclosureMediaType: "audio/mpeg", createdAt: createdAt
                    ))
                }
                return store
            },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        await model.manualCompletionRecoveryTask?.value
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let episodes = itemIDs.compactMap { itemID in model.episodes.first { $0.id == itemID.rawValue } }
        XCTAssertEqual(episodes.count, count)
        return RaceFixture(model: model, store: store, episodes: episodes, itemIDs: itemIDs)
    }
}

private struct RaceFixture {
    let model: WiltedMacModel
    let store: LocalLibraryStore
    let episodes: [WiltedMacEpisode]
    let itemIDs: [ItemID]
}

private actor RaceFirstDurableGate {
    private var held = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []

    func holdFirstOnly() async {
        guard !held else { return }
        held = true
        observers.forEach { $0.resume() }
        observers.removeAll()
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilHeld() async {
        if held { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}
