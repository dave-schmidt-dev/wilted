import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacControlCommandTests: XCTestCase {
    private static let podcastURL = URL(string: "https://feeds.example.test/show.xml")!
    private static let articleURL = URL(string: "https://feeds.example.test/news.xml")!
    private static let newArticleURL = URL(string: "https://feeds.example.test/news-v2.xml")!
    private static let failingURL = URL(string: "https://feeds.example.test/broken.xml")!

    private static let podcastXML =
        "<rss version=\"2.0\"><channel><title>Morning Show</title>"
        + "<item><guid>ep-1</guid><title>Episode One</title>"
        + "<pubDate>Mon, 01 Jan 2024 12:00:00 GMT</pubDate>"
        + "<enclosure url=\"https://media.example.test/ep-1.mp3\" type=\"audio/mpeg\" /></item></channel></rss>"
    private static let articleXML =
        "<rss version=\"2.0\"><channel><title>Daily Wire</title>"
        + "<item><guid>p-1</guid><title>Post One</title><link>https://feeds.example.test/p-1</link></item></channel></rss>"
    private static let newArticleXML =
        "<rss version=\"2.0\"><channel><title>Wire V2</title>"
        + "<item><guid>p-2</guid><title>Post Two</title><link>https://feeds.example.test/p-2</link></item></channel></rss>"

    func testEveryCommandReturnsUnavailableBeforeLibraryLoads() async throws {
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory("ctl-unavailable"),
            podcastFeedClient: PodcastFeedClient(loader: FixedBodyLoader(body: Data())),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        let commands = WiltedMacControlCommands(model: model)

        let requests: [WiltedMacControlRequest] = [
            .list,
            .follow(url: Self.podcastURL, headlinesOnly: false),
            .unfollow(feed: "item-missing", confirm: true),
            .rename(feed: "item-missing", name: "New"),
            .headlines(feed: "item-missing", on: true),
            .replace(feed: "item-missing", newURL: Self.newArticleURL, confirm: true),
            .refresh,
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
            .show(feed: "item-missing"),
            .showSet(feed: "item-missing", key: "auto-keep", value: "on", confirm: true),
            .settings,
            .set(key: "remove-ads", value: "off", confirm: true),
        ]
        for request in requests {
            let response = await commands.execute(request)
            XCTAssertFalse(response.ok)
            XCTAssertEqual(response.code, .unavailable, "\(request.command.rawValue) before bootstrap")
        }
    }

    func testFollowListRenameHeadlinesUnfollowAndConfirmLifecycle() async throws {
        let loader = ControlRoutingLoader(documents: [
            Self.podcastURL: Data(Self.podcastXML.utf8),
            Self.articleURL: Data(Self.articleXML.utf8),
        ])
        let model = try await makeReadyModel("ctl-lifecycle", loader: loader)
        let commands = WiltedMacControlCommands(model: model)
        let store = try XCTUnwrap(model.store)

        let followPod = await commands.execute(.follow(url: Self.podcastURL, headlinesOnly: false))
        XCTAssertTrue(followPod.ok, followPod.message)

        let followNews = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: true))
        XCTAssertTrue(followNews.ok, followNews.message)
        XCTAssertTrue(followNews.message.hasPrefix("Followed "), followNews.message)
        let again = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: true))
        XCTAssertTrue(again.ok, again.message)
        XCTAssertTrue(again.message.hasPrefix("Already following "), again.message)

        let listed = await commands.execute(.list)
        XCTAssertTrue(listed.ok)
        let rows = try XCTUnwrap(listed.feeds)
        XCTAssertEqual(rows.count, 2)
        let podRow = try XCTUnwrap(rows.first { $0.url == Self.podcastURL.absoluteString })
        XCTAssertEqual(podRow.kind, .podcast)
        XCTAssertFalse(podRow.headlinesOnly)
        XCTAssertTrue(podRow.shown)
        XCTAssertEqual(podRow.episodes, 1)

        let newsRow = try XCTUnwrap(rows.first { $0.url == Self.articleURL.absoluteString })
        XCTAssertEqual(newsRow.kind, .article)
        XCTAssertTrue(newsRow.headlinesOnly)
        XCTAssertTrue(newsRow.shown)

        // Rename by URL, then restore publisher title with blank string.
        let renamed = await commands.execute(.rename(feed: Self.podcastURL.absoluteString, name: "Custom Show"))
        XCTAssertTrue(renamed.ok, renamed.message)
        let savedSub = try await store.subscription(for: ItemID(rawValue: podRow.id))
        XCTAssertEqual(savedSub?.displayName, "Custom Show")

        let restored = await commands.execute(.rename(feed: podRow.id, name: "  "))
        XCTAssertTrue(restored.ok, restored.message)
        let restoredSub = try await store.subscription(for: ItemID(rawValue: podRow.id))
        XCTAssertNil(restoredSub?.displayName)

        // Headlines only: toggle off and back on for article feed, refuse podcast.
        let headlinesOff = await commands.execute(.headlines(feed: newsRow.id, on: false))
        XCTAssertTrue(headlinesOff.ok, headlinesOff.message)
        let isNewsAfterOff = try await store.isNews(feedID: ItemID(rawValue: newsRow.id))
        XCTAssertFalse(isNewsAfterOff)
        XCTAssertFalse(model.newsFeedIDs.contains(newsRow.id))

        let headlinesOn = await commands.execute(.headlines(feed: newsRow.id, on: true))
        XCTAssertTrue(headlinesOn.ok, headlinesOn.message)
        let isNewsAfterOn = try await store.isNews(feedID: ItemID(rawValue: newsRow.id))
        XCTAssertTrue(isNewsAfterOn)
        XCTAssertTrue(model.newsFeedIDs.contains(newsRow.id))

        let podHeadlines = await commands.execute(.headlines(feed: podRow.id, on: true))
        XCTAssertFalse(podHeadlines.ok)
        XCTAssertEqual(podHeadlines.code, .badRequest)

        let refreshed = await commands.execute(.refresh)
        XCTAssertTrue(refreshed.ok, refreshed.message)

        // Unfollow without confirm changes nothing and names feed and episode count.
        let needsConfirm = await commands.execute(.unfollow(feed: podRow.id, confirm: false))
        XCTAssertFalse(needsConfirm.ok)
        XCTAssertEqual(needsConfirm.code, .needsConfirm)
        XCTAssertTrue(needsConfirm.message.contains("Morning Show"))
        XCTAssertTrue(needsConfirm.message.contains("1"))
        let stillThere = try await store.subscription(for: ItemID(rawValue: podRow.id))
        XCTAssertNotNil(stillThere)

        let unfollowed = await commands.execute(.unfollow(feed: podRow.id, confirm: true))
        XCTAssertTrue(unfollowed.ok, unfollowed.message)
        let gone = try await store.subscription(for: ItemID(rawValue: podRow.id))
        XCTAssertNil(gone)
        XCTAssertFalse(model.subscriptions.contains { $0.id == podRow.id })

        // Unknown feed returns not-found across feed-targeted commands.
        for request in [
            WiltedMacControlRequest.unfollow(feed: "item-nope", confirm: true),
            .rename(feed: "item-nope", name: "X"),
            .headlines(feed: "item-nope", on: true),
            .replace(feed: "item-nope", newURL: Self.newArticleURL, confirm: true),
        ] {
            let response = await commands.execute(request)
            XCTAssertFalse(response.ok)
            XCTAssertEqual(response.code, .notFound)
        }
    }

    func testBusyDuringRefresh() async throws {
        let loader = ControlHoldableLoader(documents: [
            Self.podcastURL: Data(Self.podcastXML.utf8),
            Self.articleURL: Data(Self.articleXML.utf8),
            Self.newArticleURL: Data(Self.newArticleXML.utf8),
        ])
        let model = try await makeReadyModel("ctl-busy", loader: loader)
        addTeardownBlock { await loader.release() }
        let commands = WiltedMacControlCommands(model: model)

        await loader.release()
        let followedPod = await commands.execute(.follow(url: Self.podcastURL, headlinesOnly: false))
        XCTAssertTrue(followedPod.ok)
        let followedNews = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: true))
        XCTAssertTrue(followedNews.ok)

        await loader.arm()
        model.refreshPodcastFeeds()
        await loader.waitUntilHeld()

        let busyRefresh = await commands.execute(.refresh)
        XCTAssertEqual(busyRefresh.code, .busy)
        let busyFollow = await commands.execute(.follow(url: Self.newArticleURL, headlinesOnly: true))
        XCTAssertEqual(busyFollow.code, .busy)
        let busyReplace = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: Self.newArticleURL, confirm: true)
        )
        XCTAssertEqual(busyReplace.code, .busy)

        await loader.release()
        await model.waitForPodcastOperations()
    }

    func testReplaceValidationConfirmFailureAndSuccessWithCustomName() async throws {
        let loader = ControlRoutingLoader(documents: [
            Self.podcastURL: Data(Self.podcastXML.utf8),
            Self.articleURL: Data(Self.articleXML.utf8),
            Self.newArticleURL: Data(Self.newArticleXML.utf8),
        ])
        let model = try await makeReadyModel("ctl-replace", loader: loader)
        let commands = WiltedMacControlCommands(model: model)
        let store = try XCTUnwrap(model.store)

        let podFollowed = await commands.execute(.follow(url: Self.podcastURL, headlinesOnly: false))
        XCTAssertTrue(podFollowed.ok)
        let newsFollowed = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: true))
        XCTAssertTrue(newsFollowed.ok)
        let renamed = await commands.execute(.rename(feed: Self.articleURL.absoluteString, name: "My Wire"))
        XCTAssertTrue(renamed.ok)

        // Podcast refused.
        let podReplace = await commands.execute(
            .replace(feed: Self.podcastURL.absoluteString, newURL: Self.newArticleURL, confirm: true)
        )
        XCTAssertEqual(podReplace.code, .badRequest)

        // Non-headlines article feed refused.
        let off = await commands.execute(.headlines(feed: Self.articleURL.absoluteString, on: false))
        XCTAssertTrue(off.ok)
        let nonHeadlinesReplace = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: Self.newArticleURL, confirm: true)
        )
        XCTAssertEqual(nonHeadlinesReplace.code, .badRequest)
        let backOn = await commands.execute(.headlines(feed: Self.articleURL.absoluteString, on: true))
        XCTAssertTrue(backOn.ok)

        // Equivalent URL refused (uppercase host, default port, fragment).
        let equivalent = try XCTUnwrap(URL(string: "https://FEEDS.EXAMPLE.TEST:443/news.xml#top"))
        let sameReplace = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: equivalent, confirm: true)
        )
        XCTAssertEqual(sameReplace.code, .badRequest)

        // Already-followed destination refused.
        let dupReplace = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: Self.podcastURL, confirm: true)
        )
        XCTAssertEqual(dupReplace.code, .badRequest)

        // Without confirm changes nothing.
        let confirmReplace = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: Self.newArticleURL, confirm: false)
        )
        XCTAssertEqual(confirmReplace.code, .needsConfirm)
        XCTAssertTrue(confirmReplace.message.contains("My Wire"))
        XCTAssertEqual(model.subscriptions.count, 2)

        // When following the new feed fails, the old feed stays untouched.
        let failedReplace = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: Self.failingURL, confirm: true)
        )
        XCTAssertFalse(failedReplace.ok)
        XCTAssertEqual(failedReplace.code, .failed)
        let oldID = try ItemID.articleFeed(canonicalFeedURL: Self.articleURL)
        let oldStillPresent = try await store.subscription(for: oldID)
        XCTAssertNotNil(oldStillPresent)

        // Successful replace carries over custom name and removes old feed.
        let succeeded = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: Self.newArticleURL, confirm: true)
        )
        XCTAssertTrue(succeeded.ok, succeeded.message)
        let newID = try ItemID.articleFeed(canonicalFeedURL: Self.newArticleURL)
        let oldAfter = try await store.subscription(for: oldID)
        let newAfter = try await store.subscription(for: newID)
        let newIsNews = try await store.isNews(feedID: newID)
        XCTAssertNil(oldAfter)
        XCTAssertEqual(newAfter?.displayName, "My Wire")
        XCTAssertTrue(newIsNews)
    }

    func testReplaceProtectsDestinationDuringFinalUnfollowAndAppliesQueuedShowHide() async throws {
        let loader = ControlRoutingLoader(documents: [
            Self.articleURL: Data(Self.articleXML.utf8),
            Self.newArticleURL: Data(Self.newArticleXML.utf8),
        ])
        let model = try await makeReadyModel("ctl-replace-race", loader: loader)
        let commands = WiltedMacControlCommands(model: model)
        let store = try XCTUnwrap(model.store)

        let followed = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: true))
        XCTAssertTrue(followed.ok)
        let newID = try ItemID.articleFeed(canonicalFeedURL: Self.newArticleURL)

        let gate = ControlGate()
        commands.beforeReplaceFinalUnfollowForTesting = { await gate.hold() }

        let replaceTask = Task {
            await commands.execute(
                .replace(feed: Self.articleURL.absoluteString, newURL: Self.newArticleURL, confirm: true)
            )
        }
        await gate.waitForHold()

        let destSub = try XCTUnwrap(model.subscriptions.first { $0.id == newID.rawValue })
        do {
            _ = try await model.commitUnsubscribe(destSub)
            XCTFail("destination removal must be refused during final unfollow")
        } catch is WiltedMacRemovalUnavailable {
            // Expected refusal while pendingFeedWrites[new] holds `.updating`.
        }

        // Queue a show/hide toggle while the final unfollow is in flight.
        model.setSubscription(destSub, enabled: false)
        XCTAssertEqual(model.queuedFeedEnabled[newID.rawValue], false)

        await gate.release()
        let result = await replaceTask.value
        XCTAssertTrue(result.ok, result.message)

        // Drain the queued setSubscription write started by replace's defer.
        await model.waitForPodcastOperations()
        let savedDest = try await store.subscription(for: newID)
        XCTAssertEqual(savedDest?.enabled, false, "queued show/hide change must apply after replace")
        XCTAssertEqual(model.subscriptions.first { $0.id == newID.rawValue }?.enabled, false)
    }

    func testReplaceReReadFailureKeepsBothFeeds() async throws {
        let loader = ControlRoutingLoader(documents: [
            Self.articleURL: Data(Self.articleXML.utf8),
            Self.newArticleURL: Data(Self.newArticleXML.utf8),
        ])
        let model = try await makeReadyModel("ctl-replace-reread-fail", loader: loader)
        let commands = WiltedMacControlCommands(model: model)
        let store = try XCTUnwrap(model.store)

        let followed = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: true))
        XCTAssertTrue(followed.ok)
        commands.beforeReplaceDestinationConfirmForTesting = { throw ControlInjectedFailure.boom }

        let result = await commands.execute(
            .replace(feed: Self.articleURL.absoluteString, newURL: Self.newArticleURL, confirm: true)
        )
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.code, .failed)
        XCTAssertTrue(result.message.localizedCaseInsensitiveContains("both"))
        let oldID = try ItemID.articleFeed(canonicalFeedURL: Self.articleURL)
        let newID = try ItemID.articleFeed(canonicalFeedURL: Self.newArticleURL)
        let oldPresent = try await store.subscription(for: oldID)
        let newPresent = try await store.subscription(for: newID)
        XCTAssertNotNil(oldPresent)
        XCTAssertNotNil(newPresent)
    }

    func testRefreshReportsPartialFailureAndAnswersCancelledRefreshOnce() async throws {
        let loader = ControlRoutingLoader(documents: [Self.podcastURL: Data(Self.podcastXML.utf8)])
        let goodID = try ItemID.derivePodcastFeed(from: Self.podcastURL)
        let badID = try ItemID.derivePodcastFeed(from: Self.failingURL)
        let partialModel = try await makeSeededModel(
            "ctl-refresh-partial",
            feeds: [(goodID, Self.podcastURL, "Good"), (badID, Self.failingURL, "Bad")],
            loader: loader
        )
        let partialCommands = WiltedMacControlCommands(model: partialModel)
        let partial = await partialCommands.execute(.refresh)
        XCTAssertFalse(partial.ok)
        XCTAssertEqual(partial.code, .failed)
        XCTAssertTrue(partial.message.contains("1 feed"))
        XCTAssertTrue(partial.message.contains("1 failed"))

        // Cancelled refresh calls completion exactly once even with a non-cooperative loader.
        let holdLoader = ControlHoldableLoader(documents: [Self.podcastURL: Data(Self.podcastXML.utf8)])
        addTeardownBlock { await holdLoader.release() }
        let cancelModel = try await makeSeededModel(
            "ctl-refresh-cancel",
            feeds: [(goodID, Self.podcastURL, "Good")],
            loader: holdLoader
        )

        var outcomes: [WiltedMacPodcastRefreshOutcome] = []
        cancelModel.refreshPodcastFeeds { outcomes.append($0) }
        await holdLoader.waitUntilHeld()
        cancelModel.cancelPodcastRefresh()
        XCTAssertEqual(outcomes, [.cancelled])
        await holdLoader.release()
        await cancelModel.waitForPodcastOperations()
        for _ in 0..<4 { await Task.yield() }
        XCTAssertEqual(outcomes, [.cancelled], "completion must fire exactly once")
    }

    func testInFlightPolicyBoardReloadDoesNotRestoreOldHeadlinesOnlyValue() async throws {
        let loader = ControlRoutingLoader(documents: [Self.articleURL: Data(Self.articleXML.utf8)])
        let model = try await makeReadyModel("ctl-board-race", loader: loader)
        let commands = WiltedMacControlCommands(model: model)

        let followed = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: false))
        XCTAssertTrue(followed.ok)
        let feedID = try ItemID.articleFeed(canonicalFeedURL: Self.articleURL).rawValue
        let board = WiltedMacFeedPolicyBoard(model: model, hasProviderKey: { false })
        let gate = ControlGate()
        var hookedOnce = false
        board.afterFeedPolicyReadHookForTesting = { _ in
            guard !hookedOnce else { return }
            hookedOnce = true
            await gate.hold()
        }

        let reloadTask = Task { await board.reload() }
        await gate.waitForHold()

        // Turn Headlines only ON while the board reload already read `false` and is suspended.
        let turnedOn = await commands.execute(.headlines(feed: feedID, on: true))
        XCTAssertTrue(turnedOn.ok, turnedOn.message)
        XCTAssertTrue(model.newsFeedIDs.contains(feedID))

        await gate.release()
        await reloadTask.value

        XCTAssertTrue(board.isNews(feedID), "stale board reload must restart and pick up true")
        XCTAssertTrue(model.newsFeedIDs.contains(feedID), "stale board reload must not revert model.newsFeedIDs")
    }

    func testFailedSavesNeverReportSuccess() async throws {
        let loader = ControlRoutingLoader(documents: [Self.articleURL: Data(Self.articleXML.utf8)])
        let model = try await makeReadyModel("ctl-failed-save", loader: loader)
        let commands = WiltedMacControlCommands(model: model)
        let store = try XCTUnwrap(model.store)

        let followed = await commands.execute(.follow(url: Self.articleURL, headlinesOnly: false))
        XCTAssertTrue(followed.ok)
        let feedID = try ItemID.articleFeed(canonicalFeedURL: Self.articleURL)
        model.subscriptionWriteHookForTesting = { throw ControlInjectedFailure.boom }

        let failedRename = await commands.execute(.rename(feed: feedID.rawValue, name: "Should Not Save"))
        XCTAssertFalse(failedRename.ok)
        XCTAssertEqual(failedRename.code, .failed)
        let savedSub = try await store.subscription(for: feedID)
        XCTAssertNil(savedSub?.displayName)

        let failedHeadlines = await commands.execute(.headlines(feed: feedID.rawValue, on: true))
        XCTAssertFalse(failedHeadlines.ok)
        XCTAssertEqual(failedHeadlines.code, .failed)
        let savedNews = try await store.isNews(feedID: feedID)
        XCTAssertFalse(savedNews)
        XCTAssertFalse(model.newsFeedIDs.contains(feedID.rawValue))
    }

    // MARK: - Helpers

    private func makeReadyModel(_ name: String, loader: any PodcastFeedLoading) async throws -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory(name),
            podcastFeedClient: PodcastFeedClient(loader: loader),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return model
    }

    private func makeSeededModel(
        _ name: String,
        feeds: [(ItemID, URL, String)],
        loader: any PodcastFeedLoading
    ) async throws -> WiltedMacModel {
        let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory(name),
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                for (id, feedURL, title) in feeds {
                    try await store.save(feed: PodcastFeed(itemID: id, canonicalURL: feedURL, title: title, createdAt: created))
                    try await store.save(subscription: PodcastSubscription(feedID: id, subscribedAt: created))
                }
                return store
            },
            podcastFeedClient: PodcastFeedClient(loader: loader),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return model
    }
}

private enum ControlInjectedFailure: Error { case boom }

private struct ControlRoutingLoader: PodcastFeedLoading {
    let documents: [URL: Data]
    func load(_ url: URL, maximumBytes: Int) async throws -> PodcastFeedHTTPResponse {
        guard let body = documents[url] else { throw URLError(.fileDoesNotExist) }
        return PodcastFeedHTTPResponse(url: url, statusCode: 200, data: Data(body.prefix(maximumBytes)))
    }
}

private actor ControlHoldableLoader: PodcastFeedLoading {
    private let documents: [URL: Data]
    private var released = false
    private var held = false
    private var holdWaiters: [CheckedContinuation<Void, Never>] = []
    private var holdObservers: [CheckedContinuation<Void, Never>] = []

    init(documents: [URL: Data]) { self.documents = documents }

    func arm() {
        released = false
        held = false
    }

    func waitUntilHeld() async {
        if held { return }
        await withCheckedContinuation { holdObservers.append($0) }
    }

    func release() {
        released = true
        let pending = holdWaiters
        holdWaiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func load(_ url: URL, maximumBytes: Int) async throws -> PodcastFeedHTTPResponse {
        held = true
        let observers = holdObservers
        holdObservers.removeAll()
        observers.forEach { $0.resume() }
        if !released {
            await withCheckedContinuation { holdWaiters.append($0) }
        }
        guard let body = documents[url] else { throw URLError(.fileDoesNotExist) }
        return PodcastFeedHTTPResponse(url: url, statusCode: 200, data: Data(body.prefix(maximumBytes)))
    }
}

private actor ControlGate {
    private var isHeld = false
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        isHeld = true
        let pending = observers
        observers.removeAll()
        pending.forEach { $0.resume() }
        if isReleased { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForHold() async {
        if isHeld { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func release() {
        isReleased = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
