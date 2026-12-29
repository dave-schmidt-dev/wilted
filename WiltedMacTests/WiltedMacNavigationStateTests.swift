import Foundation
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import WiltedProducer
import XCTest
@testable import WiltedMac

/// Navigation state is one model-owned value: switching destinations keeps it, a fresh model on the
/// same preferences restores it, stale or unknown pieces fall back to defaults, and Clear forgets it.
@MainActor
final class WiltedMacNavigationStateTests: XCTestCase {
    private func model(_ preferences: UserDefaults) -> WiltedMacModel {
        WiltedMacModel(arguments: [], preferences: preferences)
    }

    private func episode(_ id: String) -> WiltedMacEpisode {
        WiltedMacEpisode(
            id: id, title: "Episode \(id)", feedTitle: "Show", summary: "", artworkURL: nil,
            releasedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 600, playbackSeconds: 0,
            downloadState: .completed, preparationState: .prepared(summary: "Ready"))
    }

    func testFeedsLarderSettingsFeedsKeepsSelectionDisclosureAndScrollAnchor() {
        let model = model(WiltedMacTestPreferences.ephemeral())
        model.selectedNavigation = .feeds
        model.navigationState.selectedFeedEpisodeIDs = ["a", "b"]
        model.navigationState.isOffListExpanded = true
        model.scrollAnchor(for: .feeds).wrappedValue = "feeds-subscriptions"
        model.scrollAnchor(for: .larder).wrappedValue = "larder-section-ready"
        let saved = model.navigationState

        for destination in [WiltedMacNavigation.larder, .settings, .feeds] {
            model.selectedNavigation = destination
            XCTAssertEqual(model.navigationState, saved, "\(destination)")
        }
        XCTAssertEqual(model.navigationState.selectedFeedEpisodeIDs, ["a", "b"])
        XCTAssertTrue(model.navigationState.isOffListExpanded)
        XCTAssertEqual(model.scrollAnchor(for: .feeds).wrappedValue, "feeds-subscriptions")
        XCTAssertEqual(model.scrollAnchor(for: .larder).wrappedValue, "larder-section-ready")
        XCTAssertNil(model.scrollAnchor(for: .settings).wrappedValue, "each destination keeps its own anchor")
    }

    func testAFreshModelOnTheSamePreferencesReturnsFiltersSearchDraftsAndTheRest() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let first = model(preferences)
        first.larderFilter = .downloaded
        first.librarySearchQuery = "quiet"
        first.urlDraft = "https://example.test/article"
        first.podcastFeedDraft = "https://example.test/feed.xml"
        first.navigationState.isOffListExpanded = true
        first.navigationState.selectedFeedEpisodeIDs = ["a"]
        first.scrollAnchor(for: .settings).wrappedValue = "settings-sync"

        let second = model(preferences)
        XCTAssertEqual(second.larderFilter, .downloaded)
        XCTAssertEqual(second.librarySearchQuery, "quiet")
        XCTAssertEqual(second.urlDraft, "https://example.test/article")
        XCTAssertEqual(second.podcastFeedDraft, "https://example.test/feed.xml")
        XCTAssertTrue(second.navigationState.isOffListExpanded)
        XCTAssertEqual(second.navigationState.selectedFeedEpisodeIDs, ["a"])
        XCTAssertEqual(second.scrollAnchor(for: .settings).wrappedValue, "settings-sync")
    }

    /// The restored query bypasses the `librarySearchQuery` setter, and the store is not open yet when the
    /// model restores it, so the transcript read has to be scheduled once the store is ready.
    func testARestoredSearchQuerySchedulesItsTranscriptSearchOnceTheStoreIsReady() async throws {
        for (query, scheduled) in [("cormorant", true), ("co", false)] {
            let preferences = WiltedMacTestPreferences.ephemeral()
            var stored = WiltedMacNavigationState()
            stored.librarySearchQuery = query
            preferences.set(try JSONEncoder().encode(stored), forKey: WiltedMacModel.navigationStatePreferenceKey)
            let model = WiltedMacModel(
                arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("restored-search"),
                storeBootstrap: { url in try LocalLibraryStore(url: url) }, preferences: preferences)
            XCTAssertEqual(model.librarySearchQuery, query)
            model.startStoreBootstrap()
            await model.waitForStoreBootstrap()

            XCTAssertEqual(model.transcriptSearchTask != nil, scheduled, "restored query \(query)")
            await model.transcriptSearchTask?.value
            await model.close()
        }
    }

    private func created(_ model: WiltedMacModel, _ kind: PlaylistKind, _ name: String? = nil) async throws -> Playlist {
        let made = await model.createPlaylist(kind: kind, name: name)
        return try XCTUnwrap(made)
    }

    private func storeModel(_ preferences: UserDefaults) -> WiltedMacModel {
        WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("playlist-navigation"),
            storeBootstrap: { url in try LocalLibraryStore(url: url) }, preferences: preferences)
    }

    /// A playlist selection that no longer exists restores the Larder.
    func testADeletedPlaylistSelectionRestoresLarder() async throws {
        let model = storeModel(WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let playlist = try await created(model, .manual, "Gone soon")
        XCTAssertEqual(model.selectedNavigation, .playlist(playlist.id))
        model.selectedNavigation = .settings
        model.toggleSettingsTask()
        XCTAssertEqual(model.selectedNavigation, .playlist(playlist.id))

        await model.deletePlaylist(playlist.id)
        XCTAssertEqual(model.selectedNavigation, .larder)
        await model.close()
    }

    /// The selection is stored, and a relaunch keeps a playlist that exists and drops one that does not.
    func testAPlaylistSelectionSurvivesRelaunchOnlyWhileThePlaylistExists() async throws {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let first = storeModel(preferences)
        first.startStoreBootstrap()
        await first.waitForStoreBootstrap()
        let playlist = try await created(first, .automatic, "Kept")
        XCTAssertEqual(preferences.string(forKey: WiltedMacModel.selectedNavigationPreferenceKey),
                       "playlist:\(playlist.id)")

        // Same store directory is not reused by the helper, so the relaunch below has no playlists:
        // the stored selection restores first, then falls back once the playlists are read.
        let second = storeModel(preferences)
        XCTAssertEqual(second.selectedNavigation, .playlist(playlist.id), "restored before the store opens")
        second.startStoreBootstrap()
        await second.waitForStoreBootstrap()
        await second.loadPlaylists()
        XCTAssertEqual(second.selectedNavigation, .larder, "an unknown playlist falls back to the Larder")
        XCTAssertEqual(WiltedMacNavigation(rawValue: "playlist:"), nil)
        XCTAssertEqual(WiltedMacNavigation(rawValue: "playlist:abc"), .playlist("abc"))
        XCTAssertEqual(WiltedMacNavigation.playlist("a").reconciled(knownPlaylistIDs: ["a"]), .playlist("a"))
        await first.close()
        await second.close()
    }

    func testStaleAndUnknownPiecesFallBackToDefaults() throws {
        let preferences = WiltedMacTestPreferences.ephemeral()
        var stored = WiltedMacNavigationState()
        stored.selectedFeedEpisodeIDs = ["here", "gone"]
        stored.larderFilter = "No Such Group"
        stored.scrollAnchors = ["larder": "larder-section-ready", "retired-destination": "x"]
        stored.librarySearchQuery = "kept"
        preferences.set(try JSONEncoder().encode(stored), forKey: WiltedMacModel.navigationStatePreferenceKey)

        let model = model(preferences)
        XCTAssertNil(model.larderFilter, "an unknown filter defaults to Ready")
        XCTAssertEqual(model.librarySearchQuery, "kept")
        model.installEpisodeForTesting(episode("here"))
        model.pruneNavigationState()
        XCTAssertEqual(model.navigationState.selectedFeedEpisodeIDs, ["here"], "an episode that left is dropped")
        XCTAssertEqual(model.navigationState.scrollAnchors, ["larder": "larder-section-ready"])
    }

    func testAKindFilterIsRestoredAndAnUnknownOneRestoresAll() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        model(preferences).larderKind = .audiobooks
        XCTAssertEqual(model(preferences).larderKind, .audiobooks, "the kind filter persists like sort and grouping")

        preferences.set("Magazines", forKey: WiltedMacModel.larderKindPreferenceKey)
        XCTAssertEqual(model(preferences).larderKind, .all, "an unknown saved filter restores All")
    }

    /// State written while the Larder was called the Menu: `menuFilter`, a `menu` scroll key and `menu-` anchors.
    func testStateStoredUnderTheMenuNamesRestoresToTheLarder() throws {
        let legacy = #"{"menuFilter":"Ready","scrollAnchors":{"menu":"menu-section-ready","feeds":"row-1"}}"#
        let restored = WiltedMacNavigationState.restored(from: Data(legacy.utf8))
        XCTAssertEqual(restored.larderFilter, "Ready")
        XCTAssertEqual(restored.scrollAnchors, ["larder": "larder-section-ready", "feeds": "row-1"])
        // A value saved after the rename reads back, and is stored under the old filter key.
        let encoded = try JSONEncoder().encode(restored)
        XCTAssertTrue(try XCTUnwrap(String(data: encoded, encoding: .utf8)).contains("\"menuFilter\""))
        XCTAssertEqual(WiltedMacNavigationState.restored(from: encoded), restored)
    }

    func testQueueReaderAndKeptReferencesRestoreThenPruneWithoutReapplyingSort() async throws {
        let prefs = WiltedMacTestPreferences.ephemeral()
        let first = model(prefs)
        var kept = episode("keep")
        kept.feedID = "feed"
        first.navigationState.sideList = .kept
        first.navigationState.kept = [.init(kept), .init(episode("removed"))]
        first.navigationState.queueFocus = "removed"
        first.navigationState.lastFeedFocus = "removed"
        first.navigationState.reader = .init(section: "notes", itemID: "keep",
                                             destination: "larder", returnAnchor: "queue-row-removed")
        first.scrollAnchor(for: .larder).wrappedValue = "queue-row-removed"
        let second = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("bound-restore"),
                                    preferences: prefs)
        addTeardownBlock { await second.close() }
        XCTAssertEqual(second.navigationState, first.navigationState)
        let store = try LocalLibraryStore(url: second.libraryURL)
        second.store = store
        let owner = CloudKitAccountIdentity.token(for: "reader-owner")
        try await store.save(libraryAccountBinding: LocalLibraryAccountBinding(state: .bound, ownerToken: owner))
        let fixture = WiltedMacLibraryAccountFixture()
        let transport = InMemoryLibraryTransport(deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"))
        XCTAssertTrue(second.startLibrarySyncIfEnabled(environment: ["WILTED_LIBRARY_SYNC": "1"],
            transport: transport, account: fixture.source))
        XCTAssertEqual(second.libraryAccountStatus, .awaitingAccount)
        fixture.emit(.ownershipConfirmed)
        await WiltedMacHeadless.eventually("persisted owner confirmed") { second.libraryAccountStatus == .active }
        XCTAssertEqual(second.libraryAccountStatus, .active)
        XCTAssertTrue(second.libraryAccount?.approvedPublicationOwner == owner)
        XCTAssertEqual(second.navigationState, first.navigationState)
        await second.closeLibraryControllersForTermination()
        XCTAssertEqual(model(prefs).navigationState, first.navigationState)
        second.episodes = [kept]
        second.larderSort = .alphabetical
        second.pruneNavigationState()
        XCTAssertEqual(second.navigationState.kept, [.init(kept)])
        XCTAssertNil(second.navigationState.queueFocus)
        XCTAssertNil(second.navigationState.lastFeedFocus)
        XCTAssertNil(second.scrollAnchor(for: .larder).wrappedValue)
        XCTAssertNil(second.navigationState.reader?.returnAnchor)
        XCTAssertEqual(second.navigationState.reader?.section, "notes")
        XCTAssertEqual(second.larderSort, .alphabetical)
        second.episodes[0].feedID = "other"
        second.pruneNavigationState()
        XCTAssertTrue(second.navigationState.kept.isEmpty)
        second.episodes = []
        second.pruneNavigationState()
        XCTAssertNil(second.navigationState.reader)
        second.clearNavigationState()
        XCTAssertEqual(model(prefs).navigationState, .empty)
    }

    func testAStoredMenuSelectionRestoresToTheLarder() {
        XCTAssertEqual(WiltedMacNavigation.restored(from: "menu"), .larder)
        XCTAssertEqual(WiltedMacNavigation.restored(from: "larder"), .larder)
        XCTAssertEqual(WiltedMacNavigation.restored(from: "feeds"), .feeds)
    }

    func testAnAnchorAlreadyStoredUnderTheLarderBeatsALegacyOne() {
        let merged = WiltedMacNavigationState.migratingLegacyAnchors(["menu": "menu-old", "larder": "larder-new"])
        XCTAssertEqual(merged, ["larder": "larder-new"])
    }

    func testCorruptOrForeignStoredValuesRestoreTheDefaults() throws {
        let corrupt = WiltedMacTestPreferences.ephemeral()
        corrupt.set(Data("not json".utf8), forKey: WiltedMacModel.navigationStatePreferenceKey)
        XCTAssertEqual(model(corrupt).navigationState, .empty)

        let foreign = WiltedMacTestPreferences.ephemeral()
        foreign.set(Data(#"{"librarySearchQuery":"from another build","someFutureField":[1,2]}"#.utf8),
                    forKey: WiltedMacModel.navigationStatePreferenceKey)
        let restored = model(foreign)
        XCTAssertEqual(restored.librarySearchQuery, "from another build")
        XCTAssertFalse(restored.navigationState.isOffListExpanded)
    }

    func testClearForgetsTheSavedViewNowAndAtTheNextLaunch() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let model = model(preferences)
        XCTAssertFalse(model.hasRetainedNavigationState)
        model.larderFilter = .playable
        model.librarySearchQuery = "x"
        model.urlDraft = "https://example.test"
        XCTAssertTrue(model.hasRetainedNavigationState)

        model.clearNavigationState()
        XCTAssertEqual(model.navigationState, .empty)
        XCTAssertNil(model.larderFilter)
        XCTAssertEqual(model.librarySearchQuery, "")
        XCTAssertFalse(model.hasRetainedNavigationState)
        XCTAssertNil(preferences.data(forKey: WiltedMacModel.navigationStatePreferenceKey))
        XCTAssertEqual(self.model(preferences).navigationState, .empty)
    }

    /// The pages keep their state on the model, not in view-local state that a destination switch drops.
    func testFeedsKeepsSelectionOnTheModelAndHistoryInASheetAndEveryDestinationReportsItsAnchor() throws {
        let feeds = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        XCTAssertFalse(feeds.contains("@State private var isOffListExpanded"))
        XCTAssertFalse(feeds.contains("@State private var selectedFeedEpisodeIDs"))
        XCTAssertTrue(feeds.contains(".sheet(item: $presentedSheet)"))
        XCTAssertTrue(feeds.contains("presentedSheet = .history"))
        XCTAssertTrue(feeds.contains("case .history:"))
        XCTAssertTrue(feeds.contains("WiltedMacFeedHistoryView(model: model)"))
        XCTAssertTrue(feeds.contains("Button(\"Done\") { presentedSheet = nil }"))
        XCTAssertTrue(feeds.contains("model.navigationState.selectedFeedEpisodeIDs"))
        XCTAssertTrue(feeds.contains(".scrollTargetLayout()"))
        XCTAssertTrue(feeds.contains(".scrollPosition(id: model.scrollAnchor(for: .feeds), anchor: .top)"))
        let larder = try WiltedMacHeadless.viewSource("WiltedMacLarderView.swift")
        XCTAssertTrue(larder.contains("queueRows(snapshot, scrollAnchor: model.scrollAnchor(for: .larder))"))
        let rows = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Sections.swift")
        XCTAssertTrue(rows.contains(".scrollTargetLayout()"))
        XCTAssertTrue(rows.contains(".scrollPosition(id: scrollAnchor, anchor: .top)"))
        let layout = try WiltedMacHeadless.viewSource("WiltedMacDestination.swift")
        XCTAssertTrue(layout.contains("if let scrollAnchor"), "destinations bind only when they have a saved anchor")
        XCTAssertTrue(layout.contains("scrollView.scrollPosition(id: scrollAnchor, anchor: .top)"),
                      "the destination scroll position writes to its model binding")
        XCTAssertTrue(layout.contains(".scrollTargetLayout()"))
        let app = try String(
            contentsOf: WiltedMacHeadless.sourceRoot().appendingPathComponent("WiltedMac/WiltedMacApp.swift"),
            encoding: .utf8)
        XCTAssertTrue(app.contains("Button(\"Clear Saved View\")"), "the Clear action")
    }
}
