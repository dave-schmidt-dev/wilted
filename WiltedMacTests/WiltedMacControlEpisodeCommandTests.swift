import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacControlEpisodeCommandTests: XCTestCase {
    private static let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    func testNewCommandsReturnUnavailableBeforeLibraryLoads() async throws {
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory("ctl-episode-unavailable"),
            podcastFeedClient: PodcastFeedClient(loader: FixedBodyLoader(body: Data())),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        let commands = WiltedMacControlCommands(model: model)
        let requests: [WiltedMacControlRequest] = [
            .status,
            .episodes(feed: nil, state: nil, search: nil, limit: 50),
            .download(episode: "item-missing"),
            .prepare(episode: "item-missing"),
            .prepareAgain(episode: "item-missing"),
            .cancel(episode: "item-missing"),
            .remove(episode: "item-missing", confirm: true),
            .play(episode: nil),
            .play(episode: "item-missing"),
            .pause,
            .rewind,
            .forward,
            .next,
            .previous,
            .seek(seconds: 1),
        ]
        for request in requests {
            let response = await commands.execute(request)
            XCTAssertFalse(response.ok)
            XCTAssertEqual(response.code, .unavailable, "\(request.command.rawValue) before bootstrap")
            XCTAssertNil(response.episodes)
            XCTAssertNil(response.status)
        }
    }

    func testEpisodeResolutionPrefersExactIDAndRefusesAmbiguousTitles() async throws {
        let model = try await makeReadyModel("ctl-episode-resolve")
        let commands = WiltedMacControlCommands(model: model)
        let episodes = [
            episodeRow(id: "ep-id-1", title: "Daily Briefing"),
            episodeRow(id: "ep-id-2", title: "Daily Deep Dive"),
            episodeRow(id: "ep-id-3", title: "The Unique Show"),
            episodeRow(id: "briefing", title: "Exact Match Episode"),
        ]
        for row in episodes { model.installEpisodeForTesting(row) }

        let unique = await commands.execute(.remove(episode: "UNIQUE", confirm: false))
        XCTAssertEqual(unique.code, .needsConfirm)
        XCTAssertTrue(unique.message.contains("The Unique Show"), unique.message)

        let exactID = await commands.execute(.remove(episode: "briefing", confirm: false))
        XCTAssertEqual(exactID.code, .needsConfirm)
        XCTAssertTrue(exactID.message.contains("Exact Match Episode"), exactID.message)
        XCTAssertFalse(exactID.message.contains("Daily Briefing"), exactID.message)

        let ambiguous = await commands.execute(.remove(episode: "daily", confirm: false))
        XCTAssertEqual(ambiguous.code, .badRequest)
        XCTAssertTrue(ambiguous.message.contains("Daily Briefing"), ambiguous.message)
        XCTAssertTrue(ambiguous.message.contains("Daily Deep Dive"), ambiguous.message)
        XCTAssertEqual(model.episodes.count, 4, "an ambiguous lookup changes nothing")

        let missing = await commands.execute(.remove(episode: "not there", confirm: false))
        XCTAssertEqual(missing.code, .notFound)

        for number in 1...7 {
            model.installEpisodeForTesting(episodeRow(id: "shared-\(number)", title: "Shared Topic \(number)"))
        }
        let crowded = await commands.execute(.remove(episode: "shared topic", confirm: false))
        XCTAssertEqual(crowded.code, .badRequest)
        for number in 1...5 {
            XCTAssertTrue(crowded.message.contains("Shared Topic \(number)"), crowded.message)
        }
        XCTAssertFalse(crowded.message.contains("Shared Topic 6"), crowded.message)
        XCTAssertFalse(crowded.message.contains("Shared Topic 7"), crowded.message)
    }

    func testLookupIgnoresRemovedAndFinishedEpisodes() async throws {
        let model = try await makeReadyModel("ctl-episode-lookup-listed")
        let commands = WiltedMacControlCommands(model: model)
        model.installEpisodeForTesting(episodeRow(id: "live", title: "Weekly Show 3"))
        model.installEpisodeForTesting(episodeRow(id: "played", title: "Weekly Show 2", isPlayed: true))
        model.installEpisodeForTesting(episodeRow(id: "gone", title: "Weekly Show 1", retiredAt: Self.baseDate))

        let byTitle = await commands.execute(.remove(episode: "weekly show", confirm: false))
        XCTAssertEqual(byTitle.code, .needsConfirm, byTitle.message)
        XCTAssertTrue(byTitle.message.contains("Weekly Show 3"), byTitle.message)
        for id in ["played", "gone"] {
            let response = await commands.execute(.download(episode: id))
            XCTAssertEqual(response.code, .notFound, id)
        }
    }

    func testDownloadAndPrepareRefuseWorkAlreadyDoneOrRunning() async throws {
        let model = try await makeReadyModel("ctl-episode-repeat")
        let commands = WiltedMacControlCommands(model: model)
        model.installEpisodeForTesting(episodeRow(
            id: "have", title: "Have It", download: .completed, preparation: .notPrepared
        ))
        model.installEpisodeForTesting(episodeRow(id: "coming", title: "Coming", download: .queued))

        let downloaded = await commands.execute(.download(episode: "have"))
        XCTAssertEqual(downloaded.code, .badRequest)
        XCTAssertEqual(downloaded.message, "Have It is already downloaded.")
        XCTAssertNil(model.podcastDownloadTasks["have"])
        let downloading = await commands.execute(.download(episode: "coming"))
        XCTAssertEqual(downloading.message, "Coming is already downloading.")

        let running = Task<Void, Never> {}
        model.podcastPreparationTasks["have"] = running
        defer { model.podcastPreparationTasks["have"] = nil }
        let preparing = await commands.execute(.prepare(episode: "have"))
        XCTAssertEqual(preparing.code, .badRequest)
        XCTAssertEqual(preparing.message, "Have It is already being prepared.")
    }

    func testRefusalNeverRepeatsAnotherOperationsMessage() async throws {
        let model = try await makeReadyModel("ctl-episode-stale-message")
        let commands = WiltedMacControlCommands(model: model)
        model.installEpisodeForTesting(episodeRow(
            id: "quiet", title: "Quiet", download: .completed, preparation: .notPrepared
        ))
        model.podcastPreparationPipeline = nil
        model.podcastOperationMessage = "Finished Something Else."
        let response = await commands.execute(.prepare(episode: "quiet"))
        XCTAssertEqual(response.code, .failed)
        XCTAssertEqual(response.message, "Could not start preparing Quiet.")
    }

    func testEpisodesFilterSortLimitAndRowFields() async throws {
        let model = try await makeReadyModel("ctl-episode-list")
        let commands = WiltedMacControlCommands(model: model)
        let feedAURL = try XCTUnwrap(URL(string: "https://feeds.example.test/a.xml"))
        let feedBURL = try XCTUnwrap(URL(string: "https://feeds.example.test/b.xml"))
        model.subscriptions = [
            WiltedMacSubscription(
                id: "feed-a", title: "Alpha Show", feedURL: feedAURL, episodeCount: 4,
                subscribedAt: Self.baseDate, enabled: true
            ),
            WiltedMacSubscription(
                id: "feed-b", title: "Beta Show", feedURL: feedBURL, episodeCount: 2,
                subscribedAt: Self.baseDate, enabled: true
            ),
        ]
        let rows: [WiltedMacEpisode] = [
            episodeRow(
                id: "e1", title: "Alpha First", feedID: "feed-a", feedTitle: "Feed A",
                publishedAt: Self.baseDate.addingTimeInterval(5 * 86_400), duration: 120,
                download: .notDownloaded, preparation: .notPrepared
            ),
            episodeRow(
                id: "e2", title: "Beta Second", feedID: "feed-a", feedTitle: "Feed A",
                publishedAt: Self.baseDate.addingTimeInterval(4 * 86_400), duration: 240,
                download: .downloading(received: 1, expected: 2), preparation: .notPrepared
            ),
            episodeRow(
                id: "e3", title: "Gamma Third", feedID: "feed-b", feedTitle: "Feed B",
                publishedAt: nil, releasedAt: Self.baseDate.addingTimeInterval(3 * 86_400),
                duration: nil, download: .completed, preparation: .notPrepared
            ),
            episodeRow(
                id: "e4", title: "Delta Fourth", feedID: "feed-b", feedTitle: "Feed B",
                publishedAt: Self.baseDate.addingTimeInterval(2 * 86_400), duration: 360,
                download: .completed, preparation: .preparing(stage: "Queued")
            ),
            episodeRow(
                id: "e5", title: "Epsilon Fifth", feedID: "feed-a", feedTitle: "Feed A",
                publishedAt: Self.baseDate.addingTimeInterval(86_400), duration: 480,
                download: .completed, preparation: .prepared(summary: "Ready")
            ),
            episodeRow(
                id: "e6", title: "Zeta Sixth", feedID: "feed-a", feedTitle: "Feed A",
                publishedAt: Self.baseDate, duration: 600,
                download: .completed, preparation: .failed("No audio")
            ),
            episodeRow(
                id: "e7", title: "Retired", feedID: "feed-a", feedTitle: "Feed A",
                publishedAt: Self.baseDate.addingTimeInterval(9 * 86_400), duration: 60,
                download: .notDownloaded, preparation: .notPrepared,
                retiredAt: Self.baseDate, removalKind: .retired
            ),
            episodeRow(
                id: "e8", title: "Played", feedID: "feed-a", feedTitle: "Feed A",
                publishedAt: Self.baseDate.addingTimeInterval(8 * 86_400), duration: 60,
                download: .completed, preparation: .prepared(summary: "Ready"), isPlayed: true
            ),
        ]
        for row in rows { model.installEpisodeForTesting(row) }
        model.prepareAgainCandidates = ["e5": try prepareAgainCandidate("e5")]

        let all = await commands.execute(.episodes(feed: nil, state: nil, search: nil, limit: 50))
        XCTAssertTrue(all.ok, all.message)
        let allRows = try XCTUnwrap(all.episodes)
        XCTAssertEqual(allRows.map(\.id), ["e1", "e2", "e3", "e4", "e5", "e6"])
        XCTAssertEqual(all.message, "6 episodes.")
        let first = allRows[0]
        XCTAssertEqual(first.title, "Alpha First")
        XCTAssertEqual(first.feedID, "feed-a")
        XCTAssertEqual(first.feed, "Feed A")
        XCTAssertNotNil(first.published)
        XCTAssertEqual(first.durationSeconds ?? -1, 120)
        XCTAssertEqual(first.state, .available)
        XCTAssertEqual(first.status, "Not downloaded")
        XCTAssertFalse(first.canPrepareAgain)
        let third = allRows[2]
        XCTAssertNil(third.published)
        XCTAssertNil(third.durationSeconds)
        XCTAssertEqual(third.state, .downloaded)
        XCTAssertEqual(allRows[4].state, .prepared)
        XCTAssertTrue(allRows[4].canPrepareAgain)

        let expectedStates: [(WiltedMacControlEpisodeState, String)] = [
            (.available, "e1"), (.downloading, "e2"), (.downloaded, "e3"),
            (.preparing, "e4"), (.prepared, "e5"), (.failed, "e6"),
        ]
        for (state, id) in expectedStates {
            let filtered = await commands.execute(.episodes(feed: nil, state: state, search: nil, limit: 50))
            XCTAssertEqual(filtered.episodes?.map(\.id), [id], "\(state)")
        }

        let byFeedID = await commands.execute(.episodes(feed: "feed-a", state: nil, search: nil, limit: 50))
        XCTAssertEqual(byFeedID.episodes?.map(\.id), ["e1", "e2", "e5", "e6"])
        let byFeedURL = await commands.execute(
            .episodes(feed: feedAURL.absoluteString, state: nil, search: nil, limit: 50)
        )
        XCTAssertEqual(byFeedURL.episodes?.map(\.id), ["e1", "e2", "e5", "e6"])
        let unknownFeed = await commands.execute(.episodes(feed: "feed-nope", state: nil, search: nil, limit: 50))
        XCTAssertEqual(unknownFeed.code, .notFound)

        let search = await commands.execute(.episodes(feed: nil, state: nil, search: "GAMMA", limit: 50))
        XCTAssertEqual(search.episodes?.map(\.id), ["e3"])
        let feedSearch = await commands.execute(.episodes(feed: nil, state: nil, search: "feed b", limit: 50))
        XCTAssertEqual(feedSearch.episodes?.map(\.id), ["e3", "e4"])

        let cut = await commands.execute(.episodes(feed: nil, state: nil, search: nil, limit: 2))
        XCTAssertEqual(cut.episodes?.map(\.id), ["e1", "e2"])
        XCTAssertTrue(cut.message.contains("2 of 6"), cut.message)
    }

    func testPrepareAndPrepareAgainRefusals() async throws {
        let model = try await makeReadyModel("ctl-prepare-refusals")
        let commands = WiltedMacControlCommands(model: model)
        model.installEpisodeForTesting(episodeRow(
            id: "not-downloaded", title: "Not Downloaded",
            download: .notDownloaded, preparation: .notPrepared
        ))
        let notDownloaded = await commands.execute(.prepare(episode: "not-downloaded"))
        XCTAssertEqual(notDownloaded.code, .badRequest)
        XCTAssertTrue(notDownloaded.message.localizedCaseInsensitiveContains("download"), notDownloaded.message)

        model.installEpisodeForTesting(episodeRow(
            id: "already-prepared", title: "Already Prepared",
            download: .completed, preparation: .prepared(summary: "Ready")
        ))
        let alreadyPrepared = await commands.execute(.prepare(episode: "already-prepared"))
        XCTAssertEqual(alreadyPrepared.code, .badRequest)
        XCTAssertTrue(alreadyPrepared.message.contains("prepare-again"), alreadyPrepared.message)

        let refusedAgain = await commands.execute(.prepareAgain(episode: "already-prepared"))
        XCTAssertEqual(refusedAgain.code, .badRequest)
        XCTAssertTrue(refusedAgain.message.contains("older engine"), refusedAgain.message)
        XCTAssertTrue(refusedAgain.message.contains("not loaded in the player"), refusedAgain.message)

        model.prepareAgainCandidates = ["already-prepared": try prepareAgainCandidate("already-prepared")]
        model.currentPodcastEpisodeID = "already-prepared"
        let loadedRefusal = await commands.execute(.prepareAgain(episode: "already-prepared"))
        XCTAssertEqual(loadedRefusal.code, .badRequest)
    }

    func testRemoveNeedsConfirmAndReportsOnlyAfterTheStoreSavedIt() async throws {
        let (model, store, removeID, failID) = try await makeRemoveModel("ctl-remove")
        let commands = WiltedMacControlCommands(model: model)
        let itemID = try ItemID(rawValue: removeID)
        let failItemID = try ItemID(rawValue: failID)

        let refused = await commands.execute(.remove(episode: removeID, confirm: false))
        XCTAssertEqual(refused.code, .needsConfirm)
        XCTAssertTrue(refused.message.contains("Remove Me"), refused.message)
        let before = try await store.podcastLibrarySnapshot()
        XCTAssertNil(before.removalKindByEpisode[itemID])
        XCTAssertNil(before.retiredAtByEpisode[itemID])
        XCTAssertNotNil(model.episodes.first { $0.id == removeID })

        model.subscriptionWriteHookForTesting = { throw ControlEpisodeTestFailure.boom }
        let failed = await commands.execute(.remove(episode: failID, confirm: true))
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.code, .failed)
        let afterFailure = try await store.podcastLibrarySnapshot()
        XCTAssertNil(afterFailure.removalKindByEpisode[failItemID])
        XCTAssertNil(afterFailure.retiredAtByEpisode[failItemID])

        model.subscriptionWriteHookForTesting = nil
        let removed = await commands.execute(.remove(episode: "remove me", confirm: true))
        XCTAssertTrue(removed.ok, removed.message)
        XCTAssertTrue(removed.message.contains("Remove Me"), removed.message)
        let after = try await store.podcastLibrarySnapshot()
        XCTAssertNotNil(after.retiredAtByEpisode[itemID])
        XCTAssertEqual(after.removalKindByEpisode[itemID], .retired)
    }

    func testPlaybackCommandsRefuseWhenNothingIsLoaded() async throws {
        let model = try await makeReadyModel("ctl-playback-empty")
        let commands = WiltedMacControlCommands(model: model)
        let requests: [WiltedMacControlRequest] = [
            .play(episode: nil),
            .pause,
            .rewind,
            .forward,
            .next,
            .previous,
            .seek(seconds: 10),
        ]
        for request in requests {
            let response = await commands.execute(request)
            XCTAssertEqual(response.code, .badRequest, "\(request.command.rawValue)")
        }
        model.installEpisodeForTesting(episodeRow(
            id: "not-ready", title: "Not Ready", download: .notDownloaded, preparation: .notPrepared
        ))
        let notReady = await commands.execute(.play(episode: "not-ready"))
        XCTAssertEqual(notReady.code, .badRequest)
        XCTAssertTrue(notReady.message.localizedCaseInsensitiveContains("not ready"), notReady.message)
    }

    func testStatusReportsLoadedWorkWaitingDownloadsAndRefresh() async throws {
        let model = try await makeReadyModel("ctl-status")
        let commands = WiltedMacControlCommands(model: model)
        let empty = await commands.execute(.status)
        XCTAssertTrue(empty.ok, empty.message)
        let emptyStatus = try XCTUnwrap(empty.status)
        XCTAssertNil(emptyStatus.loaded)
        XCTAssertEqual(emptyStatus.preparing, [])
        XCTAssertEqual(emptyStatus.waiting.count, 0)
        XCTAssertEqual(emptyStatus.waiting.titles, [])
        XCTAssertEqual(emptyStatus.downloads, [])
        XCTAssertFalse(emptyStatus.refreshRunning)

        let loaded = episodeRow(
            id: "loaded", title: "Loaded Episode", feedTitle: "Loaded Show",
            download: .completed, preparation: .prepared(summary: "Ready")
        )
        model.installEpisodeForTesting(loaded)
        model.installEpisodeForTesting(episodeRow(
            id: "working", title: "Working Episode", feedTitle: "Working Show",
            download: .completed, preparation: .preparing(stage: "Transcribing the audio…")
        ))
        model.installEpisodeForTesting(episodeRow(
            id: "fetching", title: "Fetching Episode", feedTitle: "Fetching Show",
            download: .downloading(received: 50, expected: 100), preparation: .notPrepared
        ))
        model.preparationQueue.enter(WiltedMacWaitingPreparation(
            id: "wait-1", title: "Waiting One", source: "Show"
        ))
        model.preparationQueue.enter(WiltedMacWaitingPreparation(
            id: "wait-2", title: "Waiting Two", source: "Show"
        ))
        model.playback = nil
        model.currentPodcastEpisodeID = "loaded"
        model.playbackPositionSeconds = 42
        model.playbackDurationSeconds = 600
        model.isPlaying = true
        model.isRefreshingPodcasts = true

        let response = await commands.execute(.status)
        XCTAssertTrue(response.ok, response.message)
        let status = try XCTUnwrap(response.status)
        let item = try XCTUnwrap(status.loaded)
        XCTAssertEqual(item.id, "loaded")
        XCTAssertEqual(item.title, "Loaded Episode")
        XCTAssertEqual(item.feed, "Loaded Show")
        XCTAssertEqual(item.positionSeconds, 42)
        XCTAssertEqual(item.durationSeconds, 600)
        XCTAssertTrue(item.playing)
        XCTAssertEqual(status.preparing.map(\.id), ["working"])
        XCTAssertEqual(status.preparing.first?.title, "Working Episode")
        XCTAssertEqual(status.preparing.first?.stage, "Transcribing the audio…")
        XCTAssertEqual(status.waiting.count, 2)
        XCTAssertEqual(status.waiting.titles, ["Waiting One", "Waiting Two"])
        XCTAssertEqual(status.downloads.map(\.id), ["fetching"])
        XCTAssertEqual(status.downloads.first?.title, "Fetching Episode")
        XCTAssertTrue(status.refreshRunning)
    }

    func testIgnoredActionsAreNeverReportedAsSuccess() async throws {
        let model = try await makeReadyModel("ctl-ignored")
        let commands = WiltedMacControlCommands(model: model)

        model.installEpisodeForTesting(episodeRow(
            id: "ignored-download", title: "Ignored Download",
            download: .notDownloaded, preparation: .notPrepared
        ))
        model.podcastDownloadCoordinator = nil
        let download = await commands.execute(.download(episode: "ignored-download"))
        XCTAssertFalse(download.ok)
        XCTAssertEqual(download.code, .failed)
        XCTAssertEqual(model.episodes.first { $0.id == "ignored-download" }?.downloadState, .notDownloaded)

        model.installEpisodeForTesting(episodeRow(
            id: "ignored-prepare", title: "Ignored Prepare",
            download: .completed, preparation: .notPrepared
        ))
        model.podcastPreparationPipeline = nil
        let prepare = await commands.execute(.prepare(episode: "ignored-prepare"))
        XCTAssertFalse(prepare.ok)
        XCTAssertEqual(prepare.code, .failed)

        model.installEpisodeForTesting(episodeRow(
            id: "ignored-again", title: "Ignored Again",
            download: .completed, preparation: .prepared(summary: "Ready")
        ))
        model.prepareAgainCandidates = ["ignored-again": try prepareAgainCandidate("ignored-again")]
        let again = await commands.execute(.prepareAgain(episode: "ignored-again"))
        XCTAssertFalse(again.ok)
        XCTAssertEqual(again.code, .failed)

        model.installEpisodeForTesting(episodeRow(
            id: "ignored-play", title: "Ignored Play",
            download: .completed, preparation: .prepared(summary: "Ready")
        ))
        model.playback = nil
        let play = await commands.execute(.play(episode: "ignored-play"))
        XCTAssertFalse(play.ok)
        XCTAssertEqual(play.code, .failed)

        model.installEpisodeForTesting(episodeRow(
            id: "ignored-cancel", title: "Ignored Cancel",
            download: .downloading(received: 1, expected: 2), preparation: .notPrepared
        ))
        let cancel = await commands.execute(.cancel(episode: "ignored-cancel"))
        XCTAssertFalse(cancel.ok)
        XCTAssertEqual(cancel.code, .failed)
    }

    func testCancelWaitingAndRunningPreparationCancelsTheTask() async throws {
        let model = try await makeReadyModel("ctl-cancel")
        let commands = WiltedMacControlCommands(model: model)

        model.installEpisodeForTesting(episodeRow(
            id: "waiting-cancel", title: "Waiting Cancel",
            download: .completed, preparation: .preparing(stage: WiltedMacModel.preparationQueuedStage)
        ))
        let waitingTask = Task {
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
        }
        model.podcastPreparationTasks["waiting-cancel"] = waitingTask
        model.preparationQueue.enter(WiltedMacWaitingPreparation(
            id: "waiting-cancel", title: "Waiting Cancel", source: "Show"
        ))
        let waiting = await commands.execute(.cancel(episode: "waiting-cancel"))
        XCTAssertTrue(waiting.ok, waiting.message)
        XCTAssertTrue(waitingTask.isCancelled)
        waitingTask.cancel()

        model.installEpisodeForTesting(episodeRow(
            id: "running-cancel", title: "Running Cancel",
            download: .completed, preparation: .preparing(stage: "Preparing…")
        ))
        let runningTask = Task {
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch {}
        }
        model.podcastPreparationTasks["running-cancel"] = runningTask
        let running = await commands.execute(.cancel(episode: "running-cancel"))
        XCTAssertTrue(running.ok, running.message)
        XCTAssertTrue(runningTask.isCancelled)
        runningTask.cancel()

        model.installEpisodeForTesting(episodeRow(
            id: "nothing-cancel", title: "Nothing Cancel",
            download: .completed, preparation: .notPrepared
        ))
        let nothing = await commands.execute(.cancel(episode: "nothing-cancel"))
        XCTAssertEqual(nothing.code, .badRequest)
    }

    func testDecodingRefusesUnknownFieldsAndOutOfRangeValues() throws {
        let valid: [(String, WiltedMacControlRequest)] = [
            ("{\"v\":1,\"command\":\"status\"}", .status),
            ("{\"v\":1,\"command\":\"episodes\"}", .episodes(feed: nil, state: nil, search: nil, limit: 50)),
            (
                "{\"v\":1,\"command\":\"episodes\",\"feed\":\"f1\",\"state\":\"downloaded\",\"search\":\"q\",\"limit\":500}",
                .episodes(feed: "f1", state: .downloaded, search: "q", limit: 500)
            ),
            ("{\"v\":1,\"command\":\"download\",\"episode\":\"e1\"}", .download(episode: "e1")),
            ("{\"v\":1,\"command\":\"prepare\",\"episode\":\"e1\"}", .prepare(episode: "e1")),
            ("{\"v\":1,\"command\":\"prepare-again\",\"episode\":\"e1\"}", .prepareAgain(episode: "e1")),
            ("{\"v\":1,\"command\":\"cancel\",\"episode\":\"e1\"}", .cancel(episode: "e1")),
            ("{\"v\":1,\"command\":\"remove\",\"episode\":\"e1\"}", .remove(episode: "e1", confirm: false)),
            (
                "{\"v\":1,\"command\":\"remove\",\"episode\":\"e1\",\"confirm\":true}",
                .remove(episode: "e1", confirm: true)
            ),
            ("{\"v\":1,\"command\":\"play\"}", .play(episode: nil)),
            ("{\"v\":1,\"command\":\"play\",\"episode\":\"e1\"}", .play(episode: "e1")),
            ("{\"v\":1,\"command\":\"pause\"}", .pause),
            ("{\"v\":1,\"command\":\"rewind\"}", .rewind),
            ("{\"v\":1,\"command\":\"forward\"}", .forward),
            ("{\"v\":1,\"command\":\"next\"}", .next),
            ("{\"v\":1,\"command\":\"previous\"}", .previous),
            ("{\"v\":1,\"command\":\"seek\",\"seconds\":0}", .seek(seconds: 0)),
            ("{\"v\":1,\"command\":\"seek\",\"seconds\":12.5}", .seek(seconds: 12.5)),
        ]
        for (json, expected) in valid {
            XCTAssertEqual(
                try WiltedMacControlProtocol.decodeRequest(Data(json.utf8)), expected, json
            )
        }

        let invalid: [String] = [
            "{\"v\":1,\"command\":\"status\",\"extra\":true}",
            "{\"v\":1,\"command\":\"episodes\",\"extra\":true}",
            "{\"v\":1,\"command\":\"episodes\",\"state\":\"ready\"}",
            "{\"v\":1,\"command\":\"episodes\",\"limit\":0}",
            "{\"v\":1,\"command\":\"episodes\",\"limit\":501}",
            "{\"v\":1,\"command\":\"episodes\",\"limit\":\"5\"}",
            "{\"v\":1,\"command\":\"episodes\",\"limit\":true}",
            "{\"v\":1,\"command\":\"episodes\",\"feed\":\"  \"}",
            "{\"v\":1,\"command\":\"episodes\",\"search\":5}",
            "{\"v\":1,\"command\":\"download\"}",
            "{\"v\":1,\"command\":\"download\",\"episode\":\"  \"}",
            "{\"v\":1,\"command\":\"prepare\",\"episode\":5}",
            "{\"v\":1,\"command\":\"prepare-again\"}",
            "{\"v\":1,\"command\":\"cancel\",\"episode\":\"e1\",\"extra\":true}",
            "{\"v\":1,\"command\":\"remove\",\"episode\":\"e1\",\"confirm\":\"yes\"}",
            "{\"v\":1,\"command\":\"play\",\"episode\":\"  \"}",
            "{\"v\":1,\"command\":\"play\",\"episode\":\"e1\",\"extra\":true}",
            "{\"v\":1,\"command\":\"pause\",\"extra\":true}",
            "{\"v\":1,\"command\":\"next\",\"extra\":true}",
            "{\"v\":1,\"command\":\"seek\"}",
            "{\"v\":1,\"command\":\"seek\",\"seconds\":-1}",
            "{\"v\":1,\"command\":\"seek\",\"seconds\":\"5\"}",
            "{\"v\":1,\"command\":\"seek\",\"seconds\":null}",
            "{\"v\":1,\"command\":\"seek\",\"seconds\":5,\"extra\":true}",
        ]
        for json in invalid {
            XCTAssertThrowsError(
                try WiltedMacControlProtocol.decodeRequest(Data(json.utf8)), json
            ) { error in
                XCTAssertTrue(error is WiltedMacControlDecodeError, "\(json): \(error)")
            }
        }
    }

    func testResponseOptionalFieldsAreAbsentWhenUnset() throws {
        let existing = WiltedMacControlProtocol.encodeResponseLine(.ok("Done.", feeds: []))
        let existingObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(existing.dropLast())) as? [String: Any]
        )
        XCTAssertNil(existingObject["episodes"])
        XCTAssertNil(existingObject["status"])
        XCTAssertNotNil(existingObject["feeds"])

        let failure = WiltedMacControlProtocol.encodeResponseLine(.error(.failed, "No."))
        let failureObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(failure.dropLast())) as? [String: Any]
        )
        XCTAssertNil(failureObject["episodes"])
        XCTAssertNil(failureObject["status"])

        let row = WiltedMacControlEpisodeRow(
            id: "e1", title: "Episode", feedID: "f1", feed: "Show", published: nil,
            durationSeconds: nil, state: .available, status: "Not downloaded", canPrepareAgain: false
        )
        let list = WiltedMacControlProtocol.encodeResponseLine(.ok("1 episode.", episodes: [row]))
        let listObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(list.dropLast())) as? [String: Any]
        )
        let encodedRow = try XCTUnwrap((listObject["episodes"] as? [[String: Any]])?.first)
        XCTAssertNil(encodedRow["published"])
        XCTAssertNil(encodedRow["durationSeconds"])
        XCTAssertEqual(encodedRow["state"] as? String, "available")
    }

    // MARK: - Helpers

    private enum ControlEpisodeTestFailure: Error { case boom }

    private func makeReadyModel(_ name: String) async throws -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory(name),
            podcastDownloadTransportFactory: { StubPodcastDownloadTransport(events: []) },
            podcastPipelineRunnerFactory: { CancellingPodcastPipelineRunner() },
            podcastFeedClient: PodcastFeedClient(loader: FixedBodyLoader(body: Data())),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return model
    }

    private func makeRemoveModel(
        _ name: String
    ) async throws -> (WiltedMacModel, LocalLibraryStore, String, String) {
        let directory = wiltedTemporaryDirectory(name)
        let created = Timestamp(Self.baseDate)
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/remove.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let removeEnclosure = try XCTUnwrap(URL(string: "https://media.example.test/remove-me.mp3"))
        let removeID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "remove-me", enclosureURL: removeEnclosure
        )
        let failEnclosure = try XCTUnwrap(URL(string: "https://media.example.test/fail-me.mp3"))
        let failID = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "fail-me", enclosureURL: failEnclosure
        )
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Remove Show", createdAt: created
                ))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
                try await store.save(episode: try PodcastEpisode(
                    itemID: removeID, feedID: feedID, feedURL: feedURL, rssGUID: "remove-me",
                    title: "Remove Me", publishedTime: created, enclosureURL: removeEnclosure,
                    enclosureMediaType: "audio/mpeg", createdAt: created
                ))
                try await store.save(episode: try PodcastEpisode(
                    itemID: failID, feedID: feedID, feedURL: feedURL, rssGUID: "fail-me",
                    title: "Fail Me", publishedTime: created, enclosureURL: failEnclosure,
                    enclosureMediaType: "audio/mpeg", createdAt: created
                ))
                return store
            },
            podcastDownloadTransportFactory: { StubPodcastDownloadTransport(events: []) },
            podcastPipelineRunnerFactory: { CancellingPodcastPipelineRunner() },
            podcastFeedClient: PodcastFeedClient(loader: FixedBodyLoader(body: Data())),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let store = try XCTUnwrap(model.store)
        return (model, store, removeID.rawValue, failID.rawValue)
    }

    private func episodeRow(
        id: String,
        title: String,
        feedID: String? = "feed-a",
        feedTitle: String = "Feed A",
        publishedAt: Date? = nil,
        releasedAt: Date? = nil,
        duration: TimeInterval? = 120,
        download: WiltedMacEpisodeDownloadState = .notDownloaded,
        preparation: WiltedMacEpisodePreparationState = .notPrepared,
        isPlayed: Bool = false,
        retiredAt: Date? = nil,
        removalKind: PodcastEpisodeRemovalKind? = nil
    ) -> WiltedMacEpisode {
        WiltedMacEpisode(
            id: id, title: title, feedTitle: feedTitle, summary: "",
            artworkURL: nil, releasedAt: releasedAt ?? publishedAt ?? Self.baseDate,
            publishedAt: publishedAt, sourceDurationSeconds: duration,
            durationSeconds: duration, playbackSeconds: 0, isPlayed: isPlayed,
            retiredAt: retiredAt, removalKind: removalKind,
            downloadState: download, preparationState: preparation,
            feedID: feedID
        )
    }

    private func prepareAgainCandidate(_ id: String) throws -> PodcastPrepareAgainCandidate {
        let itemID = try ItemID(rawValue: id)
        let hash = "sha256:" + String(repeating: "a", count: 64)
        let revision = try AudioRevision(
            itemID: itemID,
            revisionID: try RevisionID(rawValue: "rev-" + String(repeating: "b", count: 64)),
            durationSeconds: 12, byteCount: 5, contentHash: hash, mediaType: "audio/mpeg",
            createdAt: Timestamp(Self.baseDate), schemaVersion: 3
        )
        return PodcastPrepareAgainCandidate(
            episodeID: itemID,
            readyRevision: StoredAudioRevision(revision: revision, mediaURL: URL(fileURLWithPath: "/dev/null")),
            isCut: true, keptTimeline: nil, sourceHash: nil,
            enclosureURL: try XCTUnwrap(URL(string: "https://media.example.test/\(id).mp3"))
        )
    }

    func testCloudKeepStatesStatusDownloadRefusalPrepareAndCancel() async throws {
        let model = try await makeReadyModel("ctl-cloud-keep")
        let commands = WiltedMacControlCommands(model: model)

        let running = episodeRow(
            id: "cloud-run", title: "Cloud Run", download: .notDownloaded,
            preparation: .preparing(stage: WiltedCloudPrepareStageText.transcribing)
        )
        let failed = episodeRow(
            id: "cloud-fail", title: "Cloud Fail", download: .notDownloaded,
            preparation: .failed(WiltedCloudPrepareFailureText.text(for: "transcription_failed"))
        )
        let kept = episodeRow(id: "cloud-kept", title: "Cloud Kept", download: .notDownloaded, preparation: .notPrepared)
        let unkept = episodeRow(id: "cloud-unkept", title: "Cloud Unkept", download: .notDownloaded, preparation: .notPrepared)
        for row in [running, failed, kept, unkept] { model.installEpisodeForTesting(row) }
        model.seedPodcastQueueMembershipForTesting(kept)

        XCTAssertEqual(WiltedMacControlCommands.episodeState(for: running), .preparing)
        XCTAssertEqual(WiltedMacControlCommands.episodeState(for: failed), .failed)

        let listed = await commands.execute(.episodes(feed: nil, state: nil, search: nil, limit: 50))
        let rowsByID = Dictionary(uniqueKeysWithValues: try XCTUnwrap(listed.episodes).map { ($0.id, $0) })
        XCTAssertEqual(rowsByID["cloud-run"]?.state, .preparing)
        XCTAssertEqual(rowsByID["cloud-run"]?.status, WiltedCloudPrepareStageText.transcribing)
        XCTAssertEqual(rowsByID["cloud-fail"]?.state, .failed)
        XCTAssertEqual(rowsByID["cloud-fail"]?.status, WiltedCloudPrepareFailureText.text(for: "transcription_failed"))

        let status = await commands.execute(.status)
        let preparing = try XCTUnwrap(status.status?.preparing)
        XCTAssertEqual(preparing.first(where: { $0.id == "cloud-run" })?.stage, WiltedCloudPrepareStageText.transcribing)

        let downloadRefused = await commands.execute(.download(episode: "cloud-run"))
        XCTAssertEqual(downloadRefused.code, .badRequest)
        XCTAssertTrue(downloadRefused.message.contains("already being prepared"), downloadRefused.message)

        // On this Mac: prepare on kept undownloaded episode keeps "Download it first."
        let localRefused = await commands.execute(.prepare(episode: "cloud-kept"))
        XCTAssertEqual(localRefused.code, .badRequest)
        XCTAssertEqual(localRefused.message, "Cloud Kept is not downloaded. Download it first.")

        // Google Cloud selected: unkept still says "Download it first."; kept without setup fails truthfully.
        model.automationSettings = model.automationSettings.settingTranscriptionModel(.cloud)
        let unkeptRefused = await commands.execute(.prepare(episode: "cloud-unkept"))
        XCTAssertEqual(unkeptRefused.code, .badRequest)
        XCTAssertEqual(unkeptRefused.message, "Cloud Unkept is not downloaded. Download it first.")

        let missingConfig = await commands.execute(.prepare(episode: "cloud-kept"))
        XCTAssertEqual(missingConfig.code, .failed)
        XCTAssertTrue(missingConfig.message.contains("Google Cloud is not set up"), missingConfig.message)

        // Nothing saved to cancel, so the command must not claim it did.
        model.cloudPreparationOpenRequestIDs["cloud-run"] = UUID().uuidString.lowercased()
        let cancelled = await commands.execute(.cancel(episode: "cloud-run"))
        XCTAssertEqual(cancelled.code, .failed)
    }

    func testCloudKeepPrepareAcceptedStartsCloudRun() async throws {
        let (model, store, episodeID, _) = try await makeRemoveModel("ctl-cloud-prepare-accept")
        let dir = model.libraryURL.deletingLastPathComponent()
        let configURL = dir.appendingPathComponent(PodcastCloudTranscriptionConfig.fileName)
        let config: [String: Any] = [
            "version": 1, "project": "wilted-test-proj", "region": "us-central1",
            "bucket": "wilted-test-bucket", "repository": "wilted-transcription",
            "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@wilted-test-proj.iam.gserviceaccount.com",
            "imageDigest": "sha256:" + String(repeating: "a", count: 64),
        ]
        try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]).write(to: configURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        let episode = try XCTUnwrap(model.episodes.first(where: { $0.id == episodeID }))
        model.seedPodcastQueueMembershipForTesting(episode)
        model.automationSettings = model.automationSettings.settingTranscriptionModel(.cloud)
        let commands = WiltedMacControlCommands(model: model)

        let accepted = await commands.execute(.prepare(episode: episodeID))
        XCTAssertTrue(accepted.ok, accepted.message)
        XCTAssertTrue(model.hasActiveCloudPreparation(episodeID))
        let ticket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeID)
        XCTAssertEqual(ticket?.state, .pending)
        XCTAssertNotNil(ticket?.cloudPreparationMark)

        let cancelled = await commands.execute(.cancel(episode: episodeID))
        XCTAssertTrue(cancelled.ok, cancelled.message)
        XCTAssertFalse(model.hasActiveCloudPreparation(episodeID))
        let after = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeID)
        XCTAssertEqual(after?.state, .cancelled)
    }
}
