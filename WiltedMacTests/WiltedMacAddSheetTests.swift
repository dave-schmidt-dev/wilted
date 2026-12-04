import Foundation
import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacAddSheetTests: XCTestCase {
    private static let audioFeed = "<rss version=\"2.0\"><channel><title>Followed show</title>"
        + "<item><guid>e1</guid><title>Episode one</title><pubDate>Mon, 29 Sep 2026 12:00:00 GMT</pubDate>"
        + "<enclosure url=\"https://media.example.test/e1.mp3\" type=\"audio/mpeg\" /></item></channel></rss>"
    private static let articleFeed = "<rss version=\"2.0\"><channel><title>Articles only</title>"
        + "<item><guid>a1</guid><title>Post</title><link>https://feeds.example.test/post</link></item></channel></rss>"

    private func bootedModel(_ name: String, feedXML: String = audioFeed) async throws -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory(name),
            podcastFeedClient: PodcastFeedClient(loader: FixedBodyLoader(body: Data(feedXML.utf8))),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        return model
    }

    nonisolated static func show(_ id: Int, _ title: String, feed: String) -> PodcastCatalogShow {
        PodcastCatalogShow(collectionID: id, title: title, feedURL: URL(string: feed)!, author: "Author \(id)")
    }

    func testFollowedShowIsMarkedAndSubscribeIsNotOffered() async throws {
        let model = try await bootedModel("add-sheet-followed")
        let followedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/followed.xml"))
        model.startPodcastSubscriptionIntake(followedURL)
        await model.waitForPodcastOperations()
        XCTAssertEqual(model.subscriptions.count, 1)

        let results = [
            Self.show(1, "Followed show", feed: followedURL.absoluteString),
            Self.show(2, "Other show", feed: "https://feeds.example.test/other.xml"),
        ]
        let session = model.makeAddSession(search: { _ in results }, linkDebounce: .zero, searchDebounce: .zero)
        session.text = "followed show"
        await session.settle()

        XCTAssertEqual(session.rows.map(\.action), [.following, .subscribe])
        session.subscribe(session.rows[0])
        await model.waitForPodcastOperations()
        XCTAssertEqual(model.subscriptions.count, 1, "a followed show is never subscribed twice")
    }

    func testPastedArticleLinkAddsOneArticle() async throws {
        let model = try await bootedModel("add-sheet-article")
        let gate = model.preparationGateForTesting
        try await gate.admit(sequence: 1)
        let page = try XCTUnwrap(URL(string: "https://blog.example.test/posts/one"))
        let session = model.makeAddSession(classify: { _ in .article }, linkDebounce: .zero, searchDebounce: .zero)
        model.presentAddSheet()

        session.text = page.absoluteString
        await session.settle()
        XCTAssertEqual(session.rows.map(\.action), [.addArticle])

        session.addArticle(session.rows[0])

        XCTAssertEqual(model.preparation?.phase, .preparing)
        XCTAssertFalse(model.isPresentingAddSheet)
        XCTAssertEqual(model.urlDraft, "")
        let store = try XCTUnwrap(model.store)
        let subject = try ItemID.derive(from: page).rawValue
        var ticket: WorkTicket?
        for _ in 0..<50 where ticket == nil {
            ticket = try await store.workTicket(kind: .articlePreparation, subjectID: subject)
            if ticket == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        XCTAssertNotNil(ticket, "exactly this article was requested")
        XCTAssertTrue(model.subscriptions.isEmpty)
        gate.release()
    }

    func testSubscribeToAFeedWithoutAudioFollowsItAsAnArticleFeedAndTheRowReadsFollowing() async throws {
        let model = try await bootedModel("add-sheet-article-feed", feedXML: Self.articleFeed)
        let feed = try XCTUnwrap(URL(string: "https://feeds.example.test/articles.xml"))
        let session = model.makeAddSession(classify: { _ in .podcastFeed }, linkDebounce: .zero, searchDebounce: .zero)
        session.text = feed.absoluteString
        await session.settle()
        XCTAssertEqual(session.rows.map(\.action), [.followArticleFeed])

        session.subscribe(session.rows[0])
        await model.waitForPodcastOperations()

        XCTAssertEqual(model.subscriptions.map(\.feedURL), [feed])
        XCTAssertEqual(model.subscriptions.map(\.title), ["Articles only"])
        XCTAssertEqual(session.rows.map(\.action), [.following])
        session.close()
        XCTAssertEqual(model.urlDraft, "")

        // An older build may have already saved the completed address.
        model.urlDraft = feed.absoluteString
        let reopened = model.makeAddSession(classify: { _ in
            XCTFail("A completed draft must not fetch the feed again")
            return .podcastFeed
        })
        reopened.start()
        await reopened.settle()
        XCTAssertEqual(reopened.text, "")
        XCTAssertTrue(reopened.rows.isEmpty)
        XCTAssertEqual(model.subscriptions.map(\.feedURL), [feed])
    }

    func testUnfollowedFeedRemainsAnUnfinishedDraft() async throws {
        let model = try await bootedModel("unfinished-add-feed")
        let url = "https://feeds.example.test/unfinished.xml"
        model.urlDraft = url
        let session = model.makeAddSession(classify: { _ in .podcastFeed }, feedHasNoAudio: { _ in false })
        session.start()
        await session.settle()
        XCTAssertEqual(session.rows.map(\.action), [.subscribe])
        session.close()
        XCTAssertEqual(model.urlDraft, url)
    }

    /// One pasted feed link per feed type: what its row offers, what it says before and after the follow,
    /// and (for the article feed) that pasting the address again later reads the same way.
    func testAnArticleFeedRowSaysArticleFeedAndOnceFollowedShowsTheFeedName() async throws {
        struct FeedCase {
            let label: String
            let feedXML: String
            let address: String
            let detail: String
            let followedTitle: String
            let offered: WiltedMacAddSession.Row.Action
            let pastesAgain: Bool
        }
        let cases = [
            FeedCase(label: "article feed", feedXML: Self.articleFeed,
                     address: "https://feeds.example.test/articles.xml", detail: "Article feed",
                     followedTitle: "Articles only", offered: .followArticleFeed, pastesAgain: true),
            FeedCase(label: "podcast feed", feedXML: Self.audioFeed,
                     address: "https://feeds.example.test/show.xml", detail: "Podcast",
                     followedTitle: "Followed show", offered: .subscribe, pastesAgain: false),
        ]
        for c in cases {
            let model = try await bootedModel("add-sheet-feed-label-\(c.label.replacingOccurrences(of: " ", with: "-"))",
                                              feedXML: c.feedXML)
            let feed = try XCTUnwrap(URL(string: c.address))
            let session = model.makeAddSession(classify: { _ in .podcastFeed }, linkDebounce: .zero, searchDebounce: .zero)
            session.text = feed.absoluteString
            await session.settle()
            XCTAssertEqual(session.rows.map(\.detail), [c.detail], "[\(c.label)] the row names the feed type")
            XCTAssertEqual(session.rows.map(\.action), [c.offered], "[\(c.label)] the offered action")
            XCTAssertEqual(session.rows.first?.feedURL, feed, "[\(c.label)] the row carries the feed address")

            session.subscribe(session.rows[0])
            await model.waitForPodcastOperations()
            XCTAssertEqual(session.rows.map(\.title), [c.followedTitle],
                           "[\(c.label)] the followed feed reads by its name, not its address")
            XCTAssertEqual(session.rows.map(\.detail), [c.detail], "[\(c.label)] the label survives the follow")

            guard c.pastesAgain else { continue }
            // Pasting the address again later reads the same way.
            let again = model.makeAddSession(classify: { _ in .podcastFeed }, linkDebounce: .zero, searchDebounce: .zero)
            again.text = feed.absoluteString
            await again.settle()
            attachPicture(of: again, named: "add-row-followed-\(c.label.replacingOccurrences(of: " ", with: "-"))")
            XCTAssertEqual(again.rows.map(\.title), [c.followedTitle], "[\(c.label)] pasted again")
            XCTAssertEqual(again.rows.map(\.detail), [c.detail], "[\(c.label)] pasted again")
        }
    }

    /// Evidence only: the sheet as the listener sees it, kept with the test results.
    private func attachPicture(of session: WiltedMacAddSession, named name: String) {
        let renderer = ImageRenderer(content: WiltedMacAddSheetContent(session: session)
            .frame(width: 520, height: 240, alignment: .top)
            .background(WiltedTheme.color(.card, scheme: .light)))
        renderer.scale = 2
        guard let image = renderer.nsImage else { return XCTFail("the sheet did not render") }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testDroppedEpubStartsAConversionAndShowsItsProgress() async throws {
        let model = try await bootedModel("add-sheet-epub")
        let book = wiltedTemporaryDirectory("add-sheet-epub-file").appendingPathComponent("Moby Dick.epub")
        let started = expectation(description: "conversion started")
        let release = AsyncGate()
        let converted = LockedURLs()
        let session = model.makeAddSession(
            convertBook: { url, progress in
                converted.append(url)
                progress(0.4, "Converting chapter 2 of 5")
                started.fulfill()
                await release.wait()
                return ([try ItemID.derive(from: XCTUnwrap(URL(string: "https://x.test/a")))], false)
            },
            importAudio: { _, _ in XCTFail("an EPUB is converted, not imported as audio"); throw CancellationError() },
            linkDebounce: .zero, searchDebounce: .zero)

        session.importBook(from: [book])
        await fulfillment(of: [started], timeout: 5)
        // The progress report reaches the session through the main actor, a beat after the start signal.
        await WiltedMacHeadless.eventually("the working fraction reaches the session") {
            session.importState == WiltedMacAddSession.ImportState.working(
                fraction: 0.4, detail: "Converting chapter 2 of 5")
        }

        XCTAssertEqual(converted.values, [book])
        XCTAssertEqual(
            session.importState, WiltedMacAddSession.ImportState.working(fraction: 0.4, detail: "Converting chapter 2 of 5"))
        XCTAssertTrue(session.isImporting)
        await release.open()
        await session.settleImport()
        XCTAssertEqual(session.importState, WiltedMacAddSession.ImportState.finished("Imported. Find it in your library."))
        XCTAssertFalse(session.isImporting)
    }

    func testCancelStopsARunningImport() async throws {
        let model = try await bootedModel("add-sheet-import-cancel")
        let book = wiltedTemporaryDirectory("add-sheet-cancel-file").appendingPathComponent("Long.pdf")
        let started = expectation(description: "conversion started")
        let session = model.makeAddSession(
            convertBook: { _, _ in
                started.fulfill()
                try await Task.sleep(nanoseconds: 60_000_000_000)
                throw BookConversionError.cancelled
            },
            linkDebounce: .zero, searchDebounce: .zero)
        session.importBook(from: [book])
        await fulfillment(of: [started], timeout: 5)

        session.cancelImport()
        XCTAssertEqual(session.importState, WiltedMacAddSession.ImportState.cancelled)
        await session.settleImport()
        XCTAssertEqual(session.importState, WiltedMacAddSession.ImportState.cancelled)
        XCTAssertFalse(session.isImporting)
    }

    func testRefusalShowsTheImportersReasonInTheSheet() async throws {
        let model = try await bootedModel("add-sheet-import-refusal")
        let directory = wiltedTemporaryDirectory("add-sheet-refusal-files")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let notes = directory.appendingPathComponent("notes.txt")
        try Data("not audio".utf8).write(to: notes)
        let session = model.makeAddSession(linkDebounce: .zero, searchDebounce: .zero)

        session.importBook(from: [notes])
        await session.settleImport()
        XCTAssertEqual(session.importState, WiltedMacAddSession.ImportState.refused("notes.txt cannot be read: it is not an audio file"))

        session.importBook(from: [])
        XCTAssertEqual(
            session.importState, WiltedMacAddSession.ImportState.refused("Choose audio files, a folder of audio files, an EPUB or a PDF."))
        session.importBook(from: [directory.appendingPathComponent("a.epub"), directory.appendingPathComponent("b.pdf")])
        XCTAssertEqual(session.importState, WiltedMacAddSession.ImportState.refused("Import one EPUB or PDF at a time, on its own."))
    }

    func testSubscribeThenRowReadsFollowing() async throws {
        let model = try await bootedModel("add-sheet-subscribe")
        let feed = try XCTUnwrap(URL(string: "https://feeds.example.test/new.xml"))
        let session = model.makeAddSession(
            search: { _ in [Self.show(7, "New show", feed: feed.absoluteString)] },
            linkDebounce: .zero, searchDebounce: .zero
        )
        session.text = "new show"
        await session.settle()
        XCTAssertEqual(session.rows.map(\.action), [.subscribe])

        session.subscribe(session.rows[0])
        await model.waitForPodcastOperations()

        XCTAssertEqual(model.subscriptions.count, 1)
        XCTAssertEqual(session.rows.map(\.action), [.following])
    }

    func testAppleShowLinkResolvesToItsFeedAndTitle() async throws {
        let model = try await bootedModel("add-sheet-apple")
        let resolved = Self.show(9, "Apple show", feed: "https://feeds.example.test/apple.xml")
        let session = model.makeAddSession(
            classify: { _ in .podcastCatalogShow(resolved) }, linkDebounce: .zero, searchDebounce: .zero
        )
        session.text = "https://podcasts.apple.com/us/podcast/apple-show/id9"
        await session.settle()

        let row = try XCTUnwrap(session.rows.first)
        XCTAssertEqual(row.title, "Apple show")
        XCTAssertEqual(row.feedURL, resolved.feedURL, "the feed, not the pasted page, is what is followed")
    }

    func testArticlePageAdvertisingAFeedOffersTheFeedAsItsOwnRow() async throws {
        let model = try await bootedModel("add-sheet-advertised")
        let feed = try XCTUnwrap(URL(string: "https://blog.example.test/feed.xml"))
        let session = model.makeAddSession(
            classify: { _ in .articleAdvertisingFeed(feed) }, linkDebounce: .zero, searchDebounce: .zero
        )
        session.text = "https://blog.example.test/posts/one"
        await session.settle()
        XCTAssertEqual(session.rows.map(\.action), [.addArticle, .subscribe])
        XCTAssertEqual(session.rows.last?.feedURL, feed)
    }

    func testUnreachableAndEmptySearchStateTheOutcome() async throws {
        let model = try await bootedModel("add-sheet-errors")
        struct Offline: Error {}
        let session = model.makeAddSession(
            search: { _ in throw Offline() }, linkDebounce: .zero, searchDebounce: .zero
        )
        session.text = "anything"
        await session.settle()
        XCTAssertTrue(session.rows.isEmpty)
        XCTAssertEqual(session.query.state, .unreachable)
        XCTAssertNotNil(session.statusMessage)

        session.text = ""
        XCTAssertEqual(session.query.state, .idle)
    }

    func testCommandNOpensTheAddSheet() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("WiltedMac/WiltedMacApp.swift"), encoding: .utf8)
        let group = try XCTUnwrap(app.range(of: "CommandGroup(replacing: .newItem)"))
        let body = String(app[group.upperBound...].prefix(220))
        XCTAssertTrue(body.contains("model.presentAddSheet()"))
        XCTAssertTrue(body.contains(".keyboardShortcut(\"n\", modifiers: .command)"))
        let rootView = try String(
            contentsOf: root.appendingPathComponent("WiltedMac/Views/WiltedMacRootView.swift"), encoding: .utf8)
        XCTAssertFalse(rootView.contains(".keyboardShortcut(\"n\""))
    }
}

/// A one-shot latch so a test can hold a fake import open.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private final class LockedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    var values: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
}
