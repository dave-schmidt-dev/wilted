import Foundation
import WiltedDomain
import WiltedLibrary
import WiltedProducer
import XCTest
@testable import WiltedMac

/// A Larder sort request that arrives while an earlier one is still being written must win. The write
/// hook holds the first queue write open, so the second request lands exactly while one is in flight.
@MainActor
final class WiltedMacLarderSortCoalescingTests: XCTestCase {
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

    private struct FailingWrite: Error {}

    private let feedURL = URL(string: "https://feeds.example.test/sort.xml")!
    private let created = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))

    /// Episodes "a", "b", "c": published in that order, titled "Episode a" ... , queued [b, a, c].
    private func model(_ name: String) async throws -> (WiltedMacModel, LocalLibraryStore, [String]) {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory(name),
            storeBootstrap: { url in try LocalLibraryStore(url: url) },
            preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let store = try XCTUnwrap(model.store)
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        try await store.save(feed: try PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Show", createdAt: created))
        var ids: [ItemID] = []
        for (index, guid) in ["a", "b", "c"].enumerated() {
            let enclosure = URL(string: "https://media.example.test/\(guid).mp3")!
            let id = try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure)
            try await store.save(episode: try PodcastEpisode(
                itemID: id, feedID: feedID, feedURL: feedURL, rssGUID: guid, title: "Episode \(guid)",
                publishedTime: Timestamp(Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400)),
                enclosureURL: enclosure, enclosureMediaType: "audio/mpeg", createdAt: created))
            ids.append(id)
        }
        let queue = [ids[1], ids[0], ids[2]]
        try await store.replacePodcastQueue(try PodcastQueueState(episodeIDs: queue))
        await model.reloadLibraryRowsForTesting()
        await model.refreshPodcastQueueState()
        installEpisodes(model, ids: ids.map(\.rawValue))
        XCTAssertNotNil(model.playback, "the sort writes through the playback controller")
        XCTAssertEqual(model.podcastQueueIDs, queue.map(\.rawValue))
        return (model, store, ids.map(\.rawValue))
    }

    /// The sort reads titles and publication dates from the model's episodes. A library reload
    /// rebuilds those rows from the store, which holds no audio for them, so callers that reload
    /// install them again.
    private func installEpisodes(_ model: WiltedMacModel, ids: [String]) {
        for (index, guid) in ["a", "b", "c"].enumerated() {
            model.installEpisodeForTesting(WiltedMacEpisode(
                id: ids[index], title: "Episode \(guid)", feedTitle: "Show", summary: "", artworkURL: nil,
                releasedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400),
                durationSeconds: 600, playbackSeconds: 0, downloadState: .completed,
                preparationState: .prepared(summary: "Ready")))
        }
    }

    private func durableQueue(_ store: LocalLibraryStore) async throws -> [String] {
        try await store.podcastQueueState().episodeIDs.map(\.rawValue)
    }

    /// Saves one report the way the builder does: a ready revision and its record, no audio file.
    private func saveReport(
        _ store: LocalLibraryStore, name: String, createdAt: Date
    ) async throws -> String {
        let itemID = try LocalLibraryStore.reportItemID(script: name, day: name)
        let revision = try AudioRevision(
            itemID: itemID, revisionID: try RevisionID(rawValue: "report-\(name)-revision"),
            durationSeconds: 120, byteCount: 1_024,
            contentHash: "sha256:" + String(repeating: "a", count: 64),
            mediaType: AudioAssembler.mediaType, createdAt: Timestamp(createdAt), schemaVersion: 1)
        let outcome = try await store.saveMorningReport(MorningReportSave(
            itemID: itemID, revision: revision,
            mediaURL: store.mediaDirectory.appendingPathComponent("\(name).m4a"),
            title: "Morning report, \(name)", createdAt: createdAt))
        XCTAssertEqual(outcome, .saved(retired: []), "the report is new, so it retires nothing")
        return itemID.rawValue
    }

    private func waitForHeldWrite(_ gate: WriteGate) async {
        for _ in 0..<500 {
            if await gate.writes >= 1 { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the first write never started")
    }

    private func settle(_ model: WiltedMacModel) async {
        await WiltedMacHeadless.eventually("the sort write settles") { !model.isApplyingLarderSort }
    }

    func testSortChangesDuringOneDelayedWriteLeaveQueueAndCaptionOnTheLastRequest() async throws {
        let (model, store, ids) = try await model("sort-coalescing")
        let (a, b, c) = (ids[0], ids[1], ids[2])
        let gate = WriteGate()
        model.larderSortWriteHookForTesting = { await gate.arrive() }

        model.larderSort = .age                    // younger first: [c, b, a]; its write is held open
        await waitForHeldWrite(gate)
        XCTAssertEqual(model.podcastQueueIDs, [c, b, a])
        model.larderSortDirection = .descending    // older first: [a, b, c]
        model.larderSort = .alphabetical           // descending titles: [c, b, a]
        model.larderSortDirection = .ascending     // the last request: [a, b, c]
        XCTAssertEqual(model.podcastQueueIDs, [a, b, c], "the local order follows every request")

        await gate.open()
        await settle(model)

        let durable = try await durableQueue(store)
        XCTAssertEqual(durable, [a, b, c], "the store holds the last request")
        XCTAssertEqual(model.podcastQueueIDs, durable)
        XCTAssertEqual(model.larderSort.displayName, "Alphabetical", "the caption names the last request")
        XCTAssertEqual(model.larderSortDirection, .ascending)
        let writes = await gate.writes
        XCTAssertEqual(writes, 2, "one write for the held request, one for the newest")
    }

    func testARequestThatEndsWhereTheHeldWriteStartedNeedsNoSecondWrite() async throws {
        let (model, store, ids) = try await model("sort-coalescing-same")
        let gate = WriteGate()
        model.larderSortWriteHookForTesting = { await gate.arrive() }

        model.larderSort = .age
        await waitForHeldWrite(gate)
        model.larderSortDirection = .descending
        model.larderSortDirection = .ascending
        await gate.open()
        await settle(model)

        let durable = try await durableQueue(store)
        XCTAssertEqual(durable, [ids[2], ids[1], ids[0]])
        XCTAssertEqual(model.podcastQueueIDs, durable)
        let writes = await gate.writes
        XCTAssertEqual(writes, 1)
    }

    func testAFailedWriteKeepsTheDurableOrderAndSaysSoWithoutRetrying() async throws {
        let (model, store, ids) = try await model("sort-coalescing-failure")
        let gate = WriteGate()
        model.larderSortWriteHookForTesting = {
            await gate.arrive()
            throw FailingWrite()
        }

        await gate.open()
        model.larderSort = .age
        await settle(model)

        XCTAssertEqual(model.podcastOperationMessage, "The Larder order could not be saved.")
        let durable = try await durableQueue(store)
        XCTAssertEqual(durable, [ids[1], ids[0], ids[2]], "the durable order is untouched")
        XCTAssertEqual(model.podcastQueueIDs, durable, "the list shows the order that is actually saved")
        XCTAssertEqual(model.larderSort, .custom, "the caption names the order the list shows")
        // A retry would be a task on this actor, so yielding runs it before the count is read.
        for _ in 0..<200 { await Task.yield() }
        let writes = await gate.writes
        XCTAssertEqual(writes, 1, "a failed write is reported once, not retried forever")
    }

    func testTheMorningReportLeadsAnAgeDescendingAndAnAlphabeticalAscendingSort() async throws {
        let cases: [(label: String, directory: String, sort: WiltedMacLarderSort,
                     direction: WiltedMacLarderSortDirection, before: String, name: String, createdAt: Date,
                     leads: String)] = [
            ("age, descending", "report-sort-age", .age, .descending, "oldest first, before the report exists",
             "age", created.date.addingTimeInterval(10 * 86_400), "the newest row still leads the oldest-first order"),
            ("alphabetical, ascending", "report-sort-alphabetical", .alphabetical, .ascending,
             "titles Episode a, b, c", "alphabetical", created.date,
             "the report leads even though its title sorts last"),
        ]
        for testCase in cases {
            let (model, store, ids) = try await self.model(testCase.directory)
            model.larderSort = testCase.sort
            model.larderSortDirection = testCase.direction
            await settle(model)
            XCTAssertEqual(model.podcastQueueIDs, ids, "\(testCase.label): \(testCase.before)")

            let report = try await saveReport(store, name: testCase.name, createdAt: testCase.createdAt)
            await model.reloadLibraryRowsForTesting()
            installEpisodes(model, ids: ids)
            await model.refreshPodcastQueueState()
            await settle(model)

            let durable = try await durableQueue(store)
            XCTAssertEqual(durable, [report] + ids, "\(testCase.label): \(testCase.leads)")
        }
    }

    func testUnknownStoredSortValuesFallBackToTheDefault() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        preferences.set("Sideways", forKey: WiltedMacModel.larderSortPreferenceKey)
        preferences.set("upward", forKey: WiltedMacModel.larderSortDirectionPreferenceKey)
        let model = WiltedMacModel(arguments: [], preferences: preferences)
        XCTAssertEqual(model.larderSort, .custom)
        XCTAssertEqual(model.larderSortDirection, .ascending)
    }

    private func book(_ id: String, title: String) -> WiltedMacEpisode {
        var book = WiltedMacEpisode(
            id: id, title: title, feedTitle: "Audiobook", summary: "Herbert", artworkURL: nil,
            releasedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 3_600, playbackSeconds: 0,
            downloadState: .completed, preparationState: .prepared(summary: "Audiobook"))
        book.audiobook = WiltedMacAudiobookDetails(
            author: "Herbert", chapters: [WiltedMacChapter(title: "One", startSeconds: 0)],
            sourceFormat: "audio", volumeIndex: 0, volumeCount: 1)
        book.isReadyMediaAvailable = true
        return book
    }

    func testTheAudiobooksFilterShowsOnlyBooksAndLeavesPlayOrderUnchanged() async throws {
        let (model, _, ids) = try await model("kind-filter")
        model.installEpisodeForTesting(book("book-1", title: "Dune"))
        model.podcastQueueIDs.insert("book-1", at: 1)
        let queue = model.podcastQueueIDs
        XCTAssertEqual(model.larderKind, .all)
        XCTAssertTrue(Set(model.larderFilteredItems.map(\.id)).isSuperset(of: ids + ["book-1"]), "All shows every kind")

        model.larderKind = .audiobooks
        XCTAssertEqual(model.larderFilteredItems.map(\.id), ["book-1"])
        XCTAssertEqual(model.larderSections().flatMap(\.items).map(\.id), ["book-1"])
        XCTAssertEqual(model.podcastQueueIDs, queue, "a presentation filter never reorders what plays")

        model.larderKind = .podcasts
        XCTAssertFalse(model.larderFilteredItems.map(\.id).contains("book-1"))
        XCTAssertEqual(Set(model.larderFilteredItems.map(\.id)), Set(ids))
        XCTAssertEqual(model.podcastQueueIDs, queue)
    }

    func testThePlayingItemStaysVisibleUnderTheOtherKindFilter() async throws {
        let cases: [(label: String, directory: String, kind: WiltedMacLarderKind, playsBook: Bool)] = [
            ("playing audiobook under Podcasts", "kind-filter-book-playing", .podcasts, true),
            ("playing podcast under Audiobooks", "kind-filter-podcast-playing", .audiobooks, false),
        ]
        for testCase in cases {
            let (model, _, ids) = try await self.model(testCase.directory)
            model.installEpisodeForTesting(book("book-1", title: "Dune"))
            model.podcastQueueIDs.insert("book-1", at: 1)
            model.isPodcastPlayback = false
            let playing = testCase.playsBook ? "book-1" : ids[0]
            model.currentPodcastEpisodeID = playing

            model.larderKind = testCase.kind
            let shown = model.larderFilteredItems.map(\.id)
            XCTAssertTrue(shown.contains(playing), "\(testCase.label): the playing item is not hidden")
            let expected = testCase.playsBook ? Set(ids + ["book-1"]) : Set([ids[0], "book-1"])
            XCTAssertEqual(Set(shown), expected, testCase.label)
        }
    }

    func testAlphabeticalOrderingIgnoresLeadingTheAcrossLibraryRows() async throws {
        let (model, store, ids) = try await model("leading-the-sort")
        let queue = model.podcastQueueIDs
        let durableBefore = try await durableQueue(store)
        XCTAssertEqual(queue, [ids[1], ids[0], ids[2]], "the fixture deliberately queues b before a")
        XCTAssertEqual(durableBefore, queue, "establish the actual durable order before comparisons")
        let titles = ["Theory", "Beta", "The AI Daily Brief", "AI Daily Brief", "Episode 10", "Episode 2"]
        let rows = titles.enumerated().map { index, title in
            book("sort-\(index)", title: title)
        }
        for row in rows { model.installEpisodeForTesting(row) }
        let ascending = ["sort-2", "sort-3", "sort-1", "sort-5", "sort-4", "sort-0"]
        XCTAssertEqual(WiltedMacModel.sortedLarderEpisodes(rows, by: .title).map(\.id), ascending)
        model.larderSortDirection = .ascending
        XCTAssertEqual(model.sortedLarderEpisodeIDs(rows.map(\.id), by: .alphabetical), ascending)
        model.larderSortDirection = .descending
        XCTAssertEqual(model.sortedLarderEpisodeIDs(rows.map(\.id), by: .alphabetical),
                       ["sort-0", "sort-4", "sort-5", "sort-1", "sort-2", "sort-3"],
                       "equal keys retain the existing ascending ID tie-break in either direction")
        model.currentPodcastEpisodeID = "sort-1"
        XCTAssertEqual(model.sortedLarderEpisodeIDs(rows.map(\.id), by: .alphabetical)[1], "sort-1",
                       "the current item keeps its queue index")
        XCTAssertEqual(rows.map(\.title), titles, "display titles remain intact")
        XCTAssertEqual(model.podcastQueueIDs, queue)
        let durable = try await durableQueue(store)
        XCTAssertEqual(durable, durableBefore, "comparing presentation orders never applies a queue write")

        let showRows = [book("show-theory", title: "Theory"), book("show-ai", title: "The AI Daily Brief")].map { row in
            WiltedMacEpisode(id: row.id, title: "Same episode", feedTitle: row.title, summary: "", artworkURL: nil,
                             releasedAt: created.date, durationSeconds: 60, playbackSeconds: 0,
                             downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        }
        XCTAssertEqual(WiltedMacModel.sortedLarderEpisodes(showRows, by: .show).map(\.id), ["show-ai", "show-theory"])
        await model.close()
    }

    func testMixedArticleAndEpisodeAlphabeticalSortPreservesDirectionAndIDTies() {
        let episode = book("z-episode", title: "The AI Daily Brief")
        let article = WiltedMacArticle(id: "a-article", title: "AI Daily Brief", source: "Show",
                                      url: URL(string: "https://example.test/article")!, isReady: true,
                                      durationSeconds: 60, createdAt: created.date)
        let theory = book("theory", title: "Theory")
        let ready = section(.playable, [.episode(theory), .episode(episode), .article(article)])
        for direction in [WiltedMacLarderSortDirection.ascending, .descending] {
            let shown = WiltedMacEpisodePresentationSections.displaySections(
                [ready], grouping: .status, sort: .alphabetical, direction: direction)
            XCTAssertEqual(shown.flatMap(\.items).map(\.id),
                           direction == .ascending ? ["a-article", "z-episode", "theory"] : ["theory", "a-article", "z-episode"])
        }
        XCTAssertEqual(ready.items.map(\.title), ["Theory", "The AI Daily Brief", "AI Daily Brief"])
    }

    func testLoadedPodcastAndCombinedArticleSubscriptionsSortByOwnerDisplayTitle() async throws {
        let (model, store, _) = try await model("leading-the-feed-sort")
        for (index, title, alias) in [(0, "Zulu publisher", Optional("The AI Daily Brief")),
                                     (1, "Theory", nil), (2, "Beta", nil)] {
            let url = URL(string: "https://feeds.example.test/title-\(index).xml")!
            let id = try ItemID.derivePodcastFeed(from: url)
            try await store.save(feed: PodcastFeed(itemID: id, canonicalURL: url, title: title, createdAt: created))
            try await store.save(subscription: PodcastSubscription(feedID: id, subscribedAt: created, displayName: alias))
        }
        let loaded = try await model.loadLibrary(from: store).subscriptions
        XCTAssertEqual(loaded.map(\.title), ["The AI Daily Brief", "Beta", "Theory"])
        XCTAssertEqual(loaded.first?.publisherTitle, "Zulu publisher")
        let articleFeed = try ArticleFeed(canonicalURL: URL(string: "https://example.test/posts.xml")!,
                                         title: "Zulu posts", createdAt: created)
        let stored = PodcastSubscription(feedID: articleFeed.itemID, subscribedAt: created, displayName: "the Aardvark")
        let combined = WiltedMacModel.subscriptionRows(loaded, articleFeeds: [articleFeed], stored: [stored])
        XCTAssertEqual(combined.map(\.title), ["the Aardvark", "The AI Daily Brief", "Beta", "Theory"])
        XCTAssertEqual(combined.first?.publisherTitle, "Zulu posts")
        let fallback = WiltedMacModel.subscriptionRows(loaded, articleFeeds: [articleFeed],
            stored: [PodcastSubscription(feedID: articleFeed.itemID, subscribedAt: created)])
        XCTAssertEqual(fallback.last?.title, "Zulu posts", "a feed without an owner alias uses its publisher title")
        await model.close()
    }

    // MARK: One grouped list

    private func article(_ id: String, ready: Bool, minutes: Double = 5, savedAt: TimeInterval = 1_700_000_000) -> WiltedMacArticle {
        WiltedMacArticle(
            id: id, title: "Article \(id)", source: "blog.example.test",
            url: URL(string: "https://blog.example.test/\(id)")!, isReady: ready,
            durationSeconds: ready ? minutes * 60 : nil, createdAt: Date(timeIntervalSince1970: savedAt))
    }

    private func episodeRow(_ id: String, seconds: Double, published: TimeInterval = 1_700_000_000) -> WiltedMacEpisode {
        WiltedMacEpisode(
            id: id, title: "Episode \(id)", feedTitle: "Show", summary: "", artworkURL: nil,
            releasedAt: Date(timeIntervalSince1970: published), durationSeconds: seconds, playbackSeconds: 0,
            downloadState: .completed, preparationState: .prepared(summary: "Ready"))
    }

    private func section(_ group: WiltedMacLarderGroup, _ items: [WiltedMacLibraryItem]) -> WiltedMacLarderSection {
        WiltedMacLarderSection(
            id: "status-\(group.rawValue)", title: group.displayName, detail: nil, statusGroup: group, items: items)
    }

    func testQueueMarkerFollowsTheLoadedMediaAndStoryContinuation() throws {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        let first = episodeRow("first", seconds: 600)
        let second = episodeRow("second", seconds: 600)
        model.episodes = [first, book("book", title: "A book"), second]
        model.podcastQueueIDs = model.episodes.map(\.id)
        model.articles = [article("reading", ready: true)]
        XCTAssertEqual(model.queuePresentation.nextID, first.id)
        model.queueUI.readyStories = ["ahead"]
        model.selectedArticleID = "reading"
        model.isNowPlaying = true
        model.larderKind = .articles
        XCTAssertNil(model.queuePresentation.nextID)
        XCTAssertFalse(model.queuePresentation.nextOutsideFilter)
        XCTAssertNil(model.queuePrecedence)
        XCTAssertNil(model.naturalPodcastEndHandler(for: try ItemID(rawValue: "reading")))
        model.selectedArticleID = nil
        model.isPodcastPlayback = true
        model.currentPodcastEpisodeID = "book"
        XCTAssertNil(model.queuePresentation.nextID)
        XCTAssertNil(model.queuePrecedence)
        XCTAssertNil(model.naturalPodcastEndHandler(for: try ItemID(rawValue: "book")))
        model.currentPodcastEpisodeID = second.id
        XCTAssertTrue(model.queuePresentation.nextOutsideFilter)
        XCTAssertEqual(model.queuePresentation.nextID, first.id)
        model.currentPodcastEpisodeID = nil
        model.isPodcastPlayback = false
        model.larderKind = .all
        let anchor = try ItemID(rawValue: "anchor")
        let suffix = try [ItemID(rawValue: "gone"), ItemID(rawValue: second.id)]
        for kind in [ListenNextContinuation.Kind.macReadyLarder, .macPlaylist] {
            model.currentListenNextStory = .init(requestID: "r", storyID: "s", title: "Reading", publisherName: "News",
                continuation: .init(kind: kind, anchorID: anchor, entryIDs: suffix))
            XCTAssertEqual(model.queuePresentation.nextID, kind == .macReadyLarder ? second.id : nil)
        }
    }

    func testFilterCountsOnlyRowsTheSelectionReveals() {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        model.episodes = ["ready", "preparing", "getting", "failed", "broken", "waiting", "new"].map {
            episodeRow($0, seconds: 120)
        }
        model.episodes[1].preparationState = .preparing(stage: "Transcribing")
        model.episodes[2].downloadState = .queued
        model.episodes[3].preparationState = .failed("Failed")
        model.episodes[4].downloadState = .failed
        model.episodes[5].preparationState = .notPrepared
        model.episodes[6].downloadState = .notDownloaded
        model.podcastQueueIDs = model.episodes.map(\.id)
        model.articles = [article("read", ready: true), article("busy", ready: false)]
        let before = model.queuePresentation
        XCTAssertEqual(before.count(for: .playable), 2)
        XCTAssertEqual(before.count(for: .available), 1)
        XCTAssertEqual(before.count(for: .downloaded), 1)
        XCTAssertEqual(before.failures.count, 2)
        XCTAssertEqual(before.active.count, 3)
        for group in WiltedMacLarderGroup.allCases {
            model.larderFilter = group
            let visible = model.queuePresentation.primarySections(filter: group).flatMap(\.items)
            XCTAssertEqual(visible.count, before.count(for: group))
            XCTAssertEqual(model.queuePresentation.count(for: .playable), 2)
        }
        model.larderFilter = .playable
        XCTAssertTrue(model.showsReady)
        model.larderFilter = .available
        XCTAssertFalse(model.showsReady)
        model.revealQueuedItem("ready")
        XCTAssertNil(model.larderFilter)
        XCTAssertTrue(model.showsReady)
        XCTAssertEqual(model.queuePresentation.nextID, "ready")
        XCTAssertFalse(model.queuePresentation.nextOutsideFilter)
    }

    func testStatusGroupsKeepTheFixedOrderReadyDownloadedNotDownloadedActiveWork() {
        var downloading = episodeRow("downloading", seconds: 60)
        downloading.downloadState = .downloading(received: 1, expected: 2)
        let synthesizing = article("synth", ready: false)
        // The model hands over Ready, Downloaded, Not downloaded, then articles still synthesizing.
        let source = [
            section(.playable, [.episode(episodeRow("ready", seconds: 60)), .article(article("prepared", ready: true))]),
            section(.downloaded, [.episode(episodeRow("near", seconds: 60))]),
            section(.available, [.episode(episodeRow("far", seconds: 60)), .episode(downloading)]),
            WiltedMacLarderSection(id: "status-synthesizing", title: "Active work", detail: nil, statusGroup: nil,
                                   items: [.article(synthesizing)]),
        ]
        let result = WiltedMacEpisodePresentationSections.displaySections(source, grouping: .status)
        XCTAssertEqual(result.map(\.title), ["Ready", "Downloaded", "Not downloaded", "Active work"])
        XCTAssertEqual(result[0].items.map(\.id), ["ready", "prepared"], "a prepared article is Ready")
        XCTAssertEqual(result[1].items.map(\.id), ["near"])
        XCTAssertEqual(result[2].items.map(\.id), ["far"])
        XCTAssertEqual(Set(result[3].items.map(\.id)), ["synth", "downloading"], "in-flight work is Active work")
    }

    func testAnArticleAndAnEpisodeInReadySortTogetherUnderAll() {
        let longEpisode = episodeRow("ep", seconds: 1_800)
        let shortArticle = article("short", ready: true, minutes: 5)
        let midArticle = article("mid", ready: true, minutes: 20)
        let ready = section(.playable, [.episode(longEpisode), .article(midArticle), .article(shortArticle)])

        let byLength = WiltedMacEpisodePresentationSections.displaySections(
            [ready], grouping: .status, sort: .length, direction: .ascending)
        XCTAssertEqual(byLength.first?.items.map(\.id), ["short", "mid", "ep"], "one comparator across row kinds")
        let longest = WiltedMacEpisodePresentationSections.displaySections(
            [ready], grouping: .status, sort: .length, direction: .descending)
        XCTAssertEqual(longest.first?.items.map(\.id), ["ep", "mid", "short"])

        let listening = WiltedMacEpisodePresentationSections.displaySections(
            [ready], grouping: .status, sort: .custom)
        XCTAssertEqual(listening.first?.items.map(\.id).first, "ep", "queued rows lead in listening order")
    }

    // MARK: Empty status sections

    func testStatusGroupingKeepsAnAdmittedGroupWithNoRowsWithItsHeadingDetail() throws {
        // The model hands over no Downloaded section when that group has no rows.
        let source = [
            section(.playable, [.episode(episodeRow("ready", seconds: 60))]),
            section(.available, [.episode(episodeRow("far", seconds: 60))]),
        ]
        let result = WiltedMacEpisodePresentationSections.displaySections(
            source, grouping: .status, statusGroups: WiltedMacLarderGroup.allCases)
        XCTAssertEqual(result.map(\.title), ["Ready", "Downloaded", "Not downloaded"])
        let downloaded = try XCTUnwrap(result.first { $0.statusGroup == .downloaded })
        XCTAssertEqual(downloaded.id, "status-Downloaded", "the model's identity, so its help identifier matches")
        XCTAssertEqual(downloaded.detail, WiltedMacLarderGroup.downloaded.detail, "the help button has its text")
        XCTAssertTrue(downloaded.items.isEmpty)
        let numbering = WiltedMacEpisodePresentationSections.visibleNumbering(result)
        XCTAssertEqual(numbering.positions, ["ready": 1, "far": 2], "an empty section numbers no rows")
        XCTAssertEqual(numbering.count, 2)
    }

    func testAStatusFilterThatExcludesDownloadedOmitsItsSection() {
        let source = [section(.playable, [.episode(episodeRow("ready", seconds: 60))])]
        let result = WiltedMacEpisodePresentationSections.displaySections(
            source, grouping: .status, statusGroups: [.playable])
        XCTAssertEqual(result.map(\.title), ["Ready"])
        XCTAssertFalse(result.contains { $0.statusGroup == .downloaded })
    }

    func testFeedAndDateGroupingStillOmitEmptySections() {
        var downloading = episodeRow("downloading", seconds: 60)
        downloading.downloadState = .downloading(received: 1, expected: 2)
        let feeds = [
            WiltedMacLarderSection(id: "feed-a", title: "A", detail: nil, statusGroup: nil,
                                   items: [.episode(episodeRow("kept", seconds: 60))]),
            WiltedMacLarderSection(id: "feed-b", title: "B", detail: nil, statusGroup: nil,
                                   items: [.episode(downloading)]),
        ]
        let byFeed = WiltedMacEpisodePresentationSections.displaySections(
            feeds, grouping: .feed, statusGroups: WiltedMacLarderGroup.allCases)
        XCTAssertEqual(byFeed.map(\.id), ["active-work", "feed-a"], "a feed emptied by Active work is dropped")

        let byDate = WiltedMacEpisodePresentationSections.displaySections(
            [section(.playable, [.episode(episodeRow("dated", seconds: 60))])],
            grouping: .date, statusGroups: WiltedMacLarderGroup.allCases)
        XCTAssertEqual(byDate.flatMap(\.items).map(\.id), ["dated"])
        XCTAssertTrue(byDate.allSatisfy { !$0.items.isEmpty && $0.statusGroup == nil },
                      "Date grouping draws no lifecycle sections")
    }

    func testAGroupWhoseRowsAreAllInFlightStaysAsAnEmptySection() {
        var downloading = episodeRow("downloading", seconds: 60)
        downloading.downloadState = .downloading(received: 1, expected: 2)
        let source = [
            section(.available, [.episode(downloading)]),
            WiltedMacLarderSection(id: "status-synthesizing", title: "Active work", detail: nil, statusGroup: nil,
                                   items: [.article(article("synth", ready: false))]),
        ]
        let result = WiltedMacEpisodePresentationSections.displaySections(
            source, grouping: .status, statusGroups: WiltedMacLarderGroup.allCases)
        XCTAssertEqual(result.map(\.title), ["Ready", "Downloaded", "Not downloaded", "Active work"])
        XCTAssertTrue(result[0].items.isEmpty)
        XCTAssertTrue(result[1].items.isEmpty)
        XCTAssertTrue(result[2].items.isEmpty, "Not downloaded keeps its heading once its row is in flight")
        XCTAssertEqual(Set(result[3].items.map(\.id)), ["downloading", "synth"])
        XCTAssertFalse(result.contains { $0.id == "status-synthesizing" }, "a groupless section is never kept empty")
    }

    func testNextActionableRowAdvancesAsFirstRowBecomesQueuedOrDownloadingAndFailureOrCancelRestoresAvailable() {
        var ep1 = episodeRow("ep-1", seconds: 100)
        let ep2 = episodeRow("ep-2", seconds: 200)
        let ep3 = episodeRow("ep-3", seconds: 300)

        // 1. Initial state: all three episodes are not downloaded (.available)
        ep1.downloadState = .notDownloaded
        var source = [section(.available, [.episode(ep1), .episode(ep2), .episode(ep3)])]
        var displayed = WiltedMacEpisodePresentationSections.displaySections(source, grouping: .status)
        XCTAssertEqual(displayed.map(\.title), ["Not downloaded"])
        XCTAssertEqual(displayed[0].items.map(\.id), ["ep-1", "ep-2", "ep-3"])

        // 2. ep1 is queued: moves to Active work (appended after Not downloaded), ep2 advances under pointer
        ep1.downloadState = .queued
        source = [section(.available, [.episode(ep1), .episode(ep2), .episode(ep3)])]
        displayed = WiltedMacEpisodePresentationSections.displaySections(source, grouping: .status)
        XCTAssertEqual(displayed.map(\.title), ["Not downloaded", "Active work"])
        XCTAssertEqual(displayed[0].items.map(\.id), ["ep-2", "ep-3"], "next actionable row advances under pointer")
        XCTAssertEqual(displayed[1].items.map(\.id), ["ep-1"], "in-flight download sits in Active work below")

        // 3. ep1 transitions to downloading: ep2 remains at the top of Not downloaded
        ep1.downloadState = .downloading(received: 50, expected: 100)
        source = [section(.available, [.episode(ep1), .episode(ep2), .episode(ep3)])]
        displayed = WiltedMacEpisodePresentationSections.displaySections(source, grouping: .status)
        XCTAssertEqual(displayed.map(\.title), ["Not downloaded", "Active work"])
        XCTAssertEqual(displayed[0].items.map(\.id), ["ep-2", "ep-3"])
        XCTAssertEqual(displayed[1].items.map(\.id), ["ep-1"])

        // 4. ep1 fails: Active work vanishes, ep1 returns to available list
        ep1.downloadState = .failed
        source = [section(.available, [.episode(ep1), .episode(ep2), .episode(ep3)])]
        displayed = WiltedMacEpisodePresentationSections.displaySections(source, grouping: .status)
        XCTAssertEqual(displayed.map(\.title), ["Not downloaded"], "Active work vanishes when nothing is in flight")
        XCTAssertEqual(displayed[0].items.map(\.id), ["ep-1", "ep-2", "ep-3"], "failed download returns to available list")

        // 5. ep1 is queued again, then cancelled: cancellation also restores ep1 to available list
        ep1.downloadState = .queued
        source = [section(.available, [.episode(ep1), .episode(ep2), .episode(ep3)])]
        displayed = WiltedMacEpisodePresentationSections.displaySections(source, grouping: .status)
        XCTAssertEqual(displayed.map(\.title), ["Not downloaded", "Active work"])
        XCTAssertEqual(displayed[0].items.map(\.id), ["ep-2", "ep-3"])

        ep1.downloadState = .cancelled
        source = [section(.available, [.episode(ep1), .episode(ep2), .episode(ep3)])]
        displayed = WiltedMacEpisodePresentationSections.displaySections(source, grouping: .status)
        XCTAssertEqual(displayed.map(\.title), ["Not downloaded"])
        XCTAssertEqual(displayed[0].items.map(\.id), ["ep-1", "ep-2", "ep-3"], "cancelled download returns to available list")
    }

    func testFeedAndDateGroupingPreserveActiveWorkAtTopAndRelativeOrder() {
        var downloading = episodeRow("ep-active", seconds: 120)
        downloading.downloadState = .downloading(received: 10, expected: 100)
        let quiet = episodeRow("ep-quiet", seconds: 120)
        let feeds = [
            WiltedMacLarderSection(id: "feed-1", title: "Feed 1", detail: nil, statusGroup: nil,
                                   items: [.episode(downloading), .episode(quiet)])
        ]
        let byFeed = WiltedMacEpisodePresentationSections.displaySections(feeds, grouping: .feed)
        XCTAssertEqual(byFeed.map(\.id), ["active-work", "feed-1"], "Feed grouping keeps Active work at the top")
        XCTAssertEqual(byFeed[0].items.map(\.id), ["ep-active"])
        XCTAssertEqual(byFeed[1].items.map(\.id), ["ep-quiet"])
    }
}
