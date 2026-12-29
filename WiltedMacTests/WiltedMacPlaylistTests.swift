import AppKit
import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer
import XCTest
@testable import WiltedMac

@MainActor
final class LoadHold {
    var entered = 0
    var release: CheckedContinuation<Void, Never>?
}

/// Playlists play in their own order on the Mac and never change the Larder: the durable queue, the
/// finished entry's place on the shelf and the queue's current episode all stay as they were.
@MainActor
final class WiltedMacPlaylistTests: XCTestCase {
    struct Fixture {
        let model: WiltedMacModel
        let ids: [ItemID]
    }

    func created(_ model: WiltedMacModel, _ kind: PlaylistKind, _ name: String? = nil) async throws -> Playlist {
        let made = await model.createPlaylist(kind: kind, name: name)
        return try XCTUnwrap(made)
    }

    private func settle() async throws {
        for _ in 0..<40 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// A model over a real store holding `count` ready episodes, the Larder queue set to the first
    /// two with the first current.
    func fixture(_ name: String, count: Int) async throws -> Fixture {
        try await Self.makeFixture(name, count: count, directory: wiltedTemporaryDirectory(name))
    }

    static func makeFixture(_ name: String, count: Int, directory: URL) async throws -> Fixture {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/\(name).xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        var ids: [ItemID] = []
        for index in 0..<count {
            let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/\(name)-\(index).mp3"))
            ids.append(try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "\(name)-\(index)", enclosureURL: enclosure))
        }
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { [ids] url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Lists", createdAt: created))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                for (index, id) in ids.enumerated() {
                    let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/\(name)-\(index).mp3"))
                    try await WiltedMacModelTests.addReadyEpisode(
                        id, guid: "\(name)-\(index)", feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                        publishedAt: created.date.addingTimeInterval(Double(index) * 60),
                        directory: directory, store: store, created: created)
                }
                try await store.replacePodcastQueue(try PodcastQueueState(
                    episodeIDs: Array(ids.prefix(2)), currentEpisodeID: ids[0]))
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        await model.loadPlaylists()
        return Fixture(model: model, ids: ids)
    }

    func testPlayingAManualPlaylistAdvancesInPlaylistOrderAndLeavesTheLarderQueueUnchanged() async throws {
        let (model, ids) = try await { let f = try await fixture("manual-order", count: 3); return (f.model, f.ids) }()
        let store = try XCTUnwrap(model.store)
        let queueBefore = try await store.podcastQueueState()

        // Playlist order is the reverse of the Larder's: third, then second.
        let playlist = try await created(model, .manual, "Backwards")
        await model.addToPlaylist(playlist.id, entryID: ids[2].rawValue)
        await model.addToPlaylist(playlist.id, entryID: ids[1].rawValue)
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], [ids[2].rawValue, ids[1].rawValue])

        model.playPlaylist(playlist)
        await model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(model.playback?.itemID, ids[2], "the playlist starts at its own first entry")
        XCTAssertTrue(model.playlistSessionIsCurrent)

        await model.simulatePodcastPlaybackReachedEndForTesting()
        await model.waitForPlaybackOperationForTesting()
        model.simulatePodcastPlaybackFinishedForTesting()
        await model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(model.playback?.itemID, ids[1], "it advances in playlist order")

        let queueAfter = try await store.podcastQueueState()
        XCTAssertEqual(queueAfter.episodeIDs, queueBefore.episodeIDs, "the Larder queue is unchanged")
        XCTAssertEqual(queueAfter.currentEpisodeID, queueBefore.currentEpisodeID)
        XCTAssertEqual(model.podcastQueueIDs, queueBefore.episodeIDs.map(\.rawValue))
        let finished = try XCTUnwrap(model.episodes.first { $0.id == ids[2].rawValue })
        XCTAssertNil(finished.retiredAt, "a finished playlist entry is not retired from the Larder")
    }

    func testCalculatedDisplayOrderAlsoSnapshotsPlayWithoutWritingPlaylistOrLarderOrder() async throws {
        let f = try await fixture("calculated-play-order", count: 3)
        let model = f.model
        let store = try XCTUnwrap(model.store)
        let queueBefore = try await store.podcastQueueState()
        let playlist = try await created(model, .manual, "Calculated")
        for id in f.ids { await model.addToPlaylist(playlist.id, entryID: id.rawValue) }
        let storedBefore = try XCTUnwrap(model.playlists.entryIDs[playlist.id])

        let displayed = model.playlistItems(playlist, sort: .age, direction: .ascending).map(\.id)
        XCTAssertEqual(displayed, f.ids.reversed().map(\.rawValue), "Age ascending presents the newest first")
        XCTAssertEqual(model.playlistItems(playlist).map(\.id), storedBefore, "Custom preserves stored playlist order")

        model.playPlaylist(playlist, sort: .age, direction: .ascending)
        XCTAssertEqual(model.playlists.session?.entryIDs, displayed, "Play snapshots the exact visible calculation")
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], storedBefore, "calculated display order is not persisted")
        let queueAfter = try await store.podcastQueueState()
        XCTAssertEqual(queueAfter, queueBefore, "playlist order never writes the Larder queue")
    }

    func testSmartPlaylistCustomKeepsNaturalMatchesWhileCalculatedOrderIsReadOnly() async throws {
        let f = try await fixture("smart-order-parity", count: 3)
        let model = f.model
        let playlist = try await created(model, .automatic, "Natural")
        let unplayed = try PlaylistRule(field: .played, comparator: .is, value: PlaylistPlayedState.unplayed.rawValue)
        let saved = await model.savePlaylistRules(playlist.id, rules: [unplayed], matchAll: true)
        XCTAssertTrue(saved)

        let natural = model.playlistItems(try XCTUnwrap(model.playlist(playlist.id))).map(\.id)
        let calculated = model.playlistItems(
            try XCTUnwrap(model.playlist(playlist.id)), sort: .alphabetical, direction: .descending
        )
        XCTAssertEqual(natural, f.ids.reversed().map(\.rawValue), "Custom keeps the current newest-first match order")
        XCTAssertEqual(Set(calculated.map(\.id)), Set(natural), "calculated order only presents the same membership")
        XCTAssertEqual(model.playlistItems(try XCTUnwrap(model.playlist(playlist.id))).map(\.id), natural)
    }

    func testVisibleManualReorderUsesBeforeTargetIndexAndRollsBackOnWriteFailure() async throws {
        let f = try await fixture("visible-reorder", count: 3)
        let model = f.model
        let store = try XCTUnwrap(model.store)
        let playlist = try await created(model, .manual, "Visible")
        for id in f.ids { await model.addToPlaylist(playlist.id, entryID: id.rawValue) }
        let visible = model.playlistItems(playlist, sort: .age, direction: .ascending).map(\.id)
        let reordered = try XCTUnwrap(WiltedMacPlaylistView.reorderedIDs(
            visible, movingID: f.ids[0].rawValue, beforeID: f.ids[1].rawValue
        ))
        XCTAssertEqual(reordered, [f.ids[2].rawValue, f.ids[0].rawValue, f.ids[1].rawValue])

        await model.reorderPlaylistEntries(playlist.id, orderedVisibleEntryIDs: reordered)
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], reordered)
        let storedAfterReorder = try await store.playlistEntryIDs(playlistID: playlist.id)
        XCTAssertEqual(storedAfterReorder, reordered)

        WiltedMacModel.playlistWriteHookForTesting = { throw NSError(domain: "Playlist reorder test", code: 1) }
        defer { WiltedMacModel.playlistWriteHookForTesting = nil }
        let failedTarget = Array(reordered.reversed())
        await model.reorderPlaylistEntries(playlist.id, orderedVisibleEntryIDs: failedTarget)
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], reordered, "a failed write restores the visible snapshot")
        let storedAfterFailure = try await store.playlistEntryIDs(playlistID: playlist.id)
        XCTAssertEqual(storedAfterFailure, reordered, "the store remains unchanged")
        XCTAssertEqual(model.playlists.failures[playlist.id], "The playlist could not be reordered.")
        XCTAssertNil(model.playlists.pending[playlist.id], "the pending token settles after failure")
    }

    func testVisibleReorderRetainsHiddenEntriesAndAssociatedRawMembership() async throws {
        let f = try await fixture("hidden-reorder-membership", count: 3)
        let model = f.model
        let store = try XCTUnwrap(model.store)
        let playlist = try await created(model, .manual, "Hidden")
        for id in f.ids { await model.addToPlaylist(playlist.id, entryID: id.rawValue) }
        let alias = try ItemID(rawValue: "hidden-alias-member")
        let missing = "episode-no-longer-in-larder"
        await model.addToPlaylist(playlist.id, entryID: alias.rawValue)
        await model.addToPlaylist(playlist.id, entryID: missing)
        await model.loadPlaylists()

        let representative = f.ids[0]
        let association = LibraryEpisodeAssociation(
            groupID: UUID(), representativeID: representative,
            memberIDs: [representative, alias], associationVersion: 1, isTerminal: false
        )
        model.episodeAssociations[representative.rawValue] = association
        model.episodeAssociations[alias.rawValue] = association
        let initialRawOrder = try XCTUnwrap(model.playlists.entryIDs[playlist.id])
        XCTAssertEqual(model.playlistItems(playlist).map(\.id), f.ids.map(\.rawValue))

        let visibleOrder = [f.ids[2].rawValue, f.ids[1].rawValue, f.ids[0].rawValue]
        await model.reorderPlaylistEntries(playlist.id, orderedVisibleEntryIDs: visibleOrder)

        let finalRawOrder = try XCTUnwrap(model.playlists.entryIDs[playlist.id])
        let persistedRawOrder = try await store.playlistEntryIDs(playlistID: playlist.id)
        XCTAssertEqual(finalRawOrder, persistedRawOrder)
        XCTAssertEqual(Set(finalRawOrder), Set(initialRawOrder), "reorder changes neither membership nor duplicate aliases")
        XCTAssertEqual(finalRawOrder.filter { $0 == alias.rawValue }.count, 1)
        XCTAssertEqual(finalRawOrder.filter { $0 == missing }.count, 1)
        XCTAssertEqual(model.playlistItems(playlist).map(\.id), visibleOrder)
    }

    func testARemoteDeletionOfTheSelectedPlaylistReturnsTheSelectionToTheLarder() async throws {
        let f = try await fixture("remote-delete", count: 2)
        let model = f.model
        let store = try XCTUnwrap(model.store)
        let playlist = try await created(model, .manual, "Doomed")
        XCTAssertEqual(model.selectedNavigation, .playlist(playlist.id))

        // The playlist disappears under the model, as an inbound sync apply would remove it.
        try await store.deletePlaylist(id: playlist.id)
        await model.reloadLibraryRowsForTesting()

        XCTAssertEqual(model.selectedNavigation, .larder)
        XCTAssertFalse(model.playlists.playlists.contains { $0.id == playlist.id })
    }

    func testTheEndOfAPlaylistStopsItWithoutTouchingTheLarder() async throws {
        let f = try await fixture("manual-end", count: 3)
        let model = f.model
        let store = try XCTUnwrap(model.store)
        let queueBefore = try await store.podcastQueueState()
        let playlist = try await created(model, .manual, "One")
        await model.addToPlaylist(playlist.id, entryID: f.ids[2].rawValue)

        model.playPlaylist(playlist)
        await model.waitForPlaybackOperationForTesting()
        await model.simulatePodcastPlaybackReachedEndForTesting()
        await model.waitForPlaybackOperationForTesting()
        model.simulatePodcastPlaybackFinishedForTesting()
        await model.waitForPlaybackOperationForTesting()

        XCTAssertNil(model.playlists.session, "the session ends with the last entry")
        XCTAssertEqual(model.playlists.message, "Finished the playlist.")
        let queueAfter = try await store.podcastQueueState()
        XCTAssertEqual(queueAfter.episodeIDs, queueBefore.episodeIDs)
        XCTAssertEqual(queueAfter.currentEpisodeID, queueBefore.currentEpisodeID)
    }

    func testWideChooserOffersOnlyMissingMembersAndAddsToThisPlaylist() async throws {
        let fixture = try await fixture("coast", count: 3)
        let model = fixture.model
        addTeardownBlock { await model.close() }
        model.installPlaybackBackendForTesting(WiltedMacScriptedBackend())
        let playlist = try await created(model, .manual, "Morning Walk")
        model.selectedNavigation = .playlist(playlist.id)
        await model.addToPlaylist(playlist.id, entryID: fixture.ids[0].rawValue)
        let choices = model.playlistChoices(for: playlist, query: "")
        XCTAssertEqual(choices.map(\.id), [fixture.ids[1].rawValue])
        let host = WiltedMacHeadless.hosted(WiltedMacRootView(model: model), size: CGSize(width: 1280, height: 752))
        defer { host.window.contentView = nil }
        try await Task.sleep(for: .milliseconds(120))
        let image = try WiltedMacHeadless.snapshot(of: host.view)
        let frame = XCTAttachment(data: try XCTUnwrap(image.representation(using: .png, properties: [:])),
                                  uniformTypeIdentifier: "public.png")
        frame.name = "playlist-chooser-1280"
        frame.lifetime = .keepAlways
        add(frame)
        let painted = try WiltedMacHeadless.recognizedLines(in: image).map(\.text).joined(separator: " ")
        for label in ["Morning Walk", "Add from Larder", "coast-0", "coast-1"] {
            XCTAssertTrue(painted.localizedCaseInsensitiveContains(label), painted)
        }
        await model.addToPlaylist(playlist.id, entryID: try XCTUnwrap(choices.first).id)
        XCTAssertTrue(model.playlistChoices(for: playlist, query: "").isEmpty)
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], fixture.ids.prefix(2).map(\.rawValue))
        XCTAssertEqual(model.podcastQueueIDs, fixture.ids.prefix(2).map(\.rawValue))
    }

    func testReorderAndRemoveEditOnlyTheManualPlaylist() async throws {
        let f = try await fixture("manual-edit", count: 3)
        let model = f.model
        let playlist = try await created(model, .manual, "Edit")
        let available = model.playlistChoices(for: playlist, query: "")
        XCTAssertEqual(Set(available.map(\.id)), Set(f.ids.prefix(2).map(\.rawValue)))
        XCTAssertTrue(model.playlistChoices(for: playlist, query: "not in the library").isEmpty)
        for id in f.ids { await model.addToPlaylist(playlist.id, entryID: id.rawValue) }
        XCTAssertTrue(model.playlistChoices(for: playlist, query: "").isEmpty)
        let raw = f.ids.map(\.rawValue)
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], raw)

        await model.movePlaylistEntry(playlist.id, entryID: raw[2], to: 0)
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], [raw[2], raw[0], raw[1]])
        await model.removeFromPlaylist(playlist.id, entryID: raw[0])
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], [raw[2], raw[1]])
        XCTAssertEqual(model.podcastQueueIDs, Array(raw.prefix(2)), "the Larder queue is not edited")
        XCTAssertTrue(model.episodes.contains { $0.id == raw[0] }, "removing from a playlist keeps the item")
        XCTAssertEqual(model.undoToast.current?.message, "Removed from playlist")
        XCTAssertEqual(model.undoToast.current?.subjects, [raw[0]])
        model.undoToast.undoCurrent()
        try await settle()
        let store = try XCTUnwrap(model.store)
        let restored = try await store.playlistEntryIDs(playlistID: playlist.id)
        XCTAssertEqual(restored, [raw[2], raw[0], raw[1]])
        XCTAssertEqual(model.playlists.entryIDs[playlist.id], restored)
    }

    func testAnAutomaticPlaylistShowsWhatItsRulesMatch() async throws {
        let f = try await fixture("automatic", count: 3)
        let model = f.model
        let playlist = try await created(model, .automatic, "Rules")
        XCTAssertTrue(model.playlistItems(playlist).isEmpty, "a new automatic playlist starts empty")

        let rule = try PlaylistRule(field: .played, comparator: .is, value: PlaylistPlayedState.unplayed.rawValue)
        let saved = await model.savePlaylistRules(playlist.id, rules: [rule], matchAll: true)
        XCTAssertTrue(saved)
        let updated = try XCTUnwrap(model.playlist(playlist.id))
        XCTAssertEqual(Set(model.playlistItems(updated).map(\.id)), Set(f.ids.map(\.rawValue)))

        let none = try PlaylistRule(field: .played, comparator: .is, value: PlaylistPlayedState.played.rawValue)
        _ = await model.savePlaylistRules(playlist.id, rules: [rule, none], matchAll: false)
        XCTAssertEqual(model.playlistItems(try XCTUnwrap(model.playlist(playlist.id))).count, 3, "any-of")
        _ = await model.savePlaylistRules(playlist.id, rules: [rule, none], matchAll: true)
        XCTAssertTrue(model.playlistItems(try XCTUnwrap(model.playlist(playlist.id))).isEmpty, "all-of")
    }

    func testNewPlaylistsGetUniqueNamesAndDeletingOneKeepsItsItems() async throws {
        let f = try await fixture("naming", count: 2)
        let model = f.model
        let first = try await created(model, .manual)
        let second = try await created(model, .automatic)
        XCTAssertEqual(first.name, "New Playlist")
        XCTAssertEqual(second.name, "New Playlist 2")
        XCTAssertEqual(model.selectedNavigation, .playlist(second.id), "a new playlist opens")
        await model.addToPlaylist(first.id, entryID: f.ids[0].rawValue)
        await model.renamePlaylist(first.id, to: "Mine")
        XCTAssertEqual(model.playlist(first.id)?.name, "Mine")
        await model.deletePlaylist(first.id)
        XCTAssertNil(model.playlist(first.id))
        XCTAssertTrue(model.episodes.contains { $0.id == f.ids[0].rawValue })
    }

    func testPlaylistLoadRefusedByDeletionLeaseDoesNotMarkItsRowUnavailable() async throws {
        let f = try await fixture("lease-refusal", count: 1)
        let model = f.model
        let backend = WiltedMacScriptedBackend()
        model.installPlaybackBackendForTesting(backend)
        let playlist = try await created(model, .manual, "Leased")
        await model.addToPlaylist(playlist.id, entryID: f.ids[0].rawValue)
        let id = f.ids[0]
        let controller = try XCTUnwrap(model.playback)
        let lease = try XCTUnwrap(controller.leaseMediaForDeletion([id]))

        model.playPlaylist(playlist)
        await model.waitForPlaybackOperationForTesting()

        XCTAssertNil(model.playbackCommands.failure)
        XCTAssertNil(model.playbackError)
        XCTAssertTrue(try XCTUnwrap(model.episodes.first { $0.id == id.rawValue }).isReadyMediaAvailable)
        XCTAssertEqual(model.playlists.session?.entryIDs, [id.rawValue], "the refused row stays in the playlist session")
        XCTAssertNil(controller.itemID)
        XCTAssertEqual(backend.loadCount, 0, "the leased file never reached the backend")

        controller.release(lease)
        model.playPlaylist(playlist)
        await model.waitForPlaybackOperationForTesting()
        XCTAssertEqual(controller.itemID, id)
        XCTAssertEqual(backend.loadCount, 1)
        await model.close()
    }

    func testALoadThatFinishesAfterANewerOneNeverRevertsANewPlaylistOrItsSelection() async throws {
        let f = try await fixture("stale-load", count: 1)
        let model = f.model
        let hold = LoadHold()
        WiltedMacModel.afterPlaylistsRead = {
            hold.entered += 1
            // Only the first load (the one started before the playlist exists) is held.
            if hold.entered == 1 { await withCheckedContinuation { hold.release = $0 } }
        }
        defer { WiltedMacModel.afterPlaylistsRead = nil }

        let stale = Task { await model.loadPlaylists() }
        for _ in 0..<400 where hold.release == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertNotNil(hold.release, "the older load is suspended after its read")

        let fresh = try await created(model, .manual, "Fresh")
        XCTAssertEqual(model.selectedNavigation, .playlist(fresh.id))
        hold.release?.resume()
        await stale.value

        XCTAssertEqual(model.playlists.playlists.map(\.id), [fresh.id], "the stale read did not erase the new playlist")
        XCTAssertEqual(model.selectedNavigation, .playlist(fresh.id), "nor push the selection back to the Larder")
    }

}
