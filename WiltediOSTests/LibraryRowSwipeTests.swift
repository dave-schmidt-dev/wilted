import SwiftUI
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// The Larder row's swipe states and what they do. A real finger swipe cannot be injected headlessly, so
/// the states are checked as data, and the same actions are driven through VoiceOver's custom actions on
/// the hosted row, which run the swipe's own handler (and so its confirmation).
@MainActor
final class LibraryRowSwipeTests: XCTestCase {
    private var fixture: LibraryViewFixture!

    override func setUp() async throws {
        await HostedAccessibility.prepare()
        fixture = try LibraryViewFixture()
    }
    override func tearDown() async throws { fixture.tearDown() }

    // MARK: States

    func testNotDownloadedSwipesRightToRemoveAndLeftToDownload() {
        for media: LibraryMediaState in [.available, .failed("x"), .notPrepared] {
            XCTAssertEqual(LibrarySwipe.leading(media: media, canMarkCompleted: false), [.removeFromLarder], "\(media)")
            XCTAssertEqual(LibrarySwipe.trailing(media: media, isPlaying: false), [.download], "\(media)")
        }
        let running = LibraryMediaState.downloading(bytes: 4, total: 10, since: Date())
        XCTAssertEqual(LibrarySwipe.trailing(media: running, isPlaying: false), [], "a running transfer is cancelled by its ring")
        XCTAssertEqual(LibrarySwipe.leading(media: running, canMarkCompleted: false), [.removeFromLarder])
    }

    func testDownloadedSwipesRightToMarkCompletedAndLeftToPlay() {
        XCTAssertEqual(LibrarySwipe.leading(media: .onPhone, canMarkCompleted: true), [.markCompleted])
        XCTAssertEqual(LibrarySwipe.leading(media: .onPhone, canMarkCompleted: false), [], "W-INV-010: only a started row")
        XCTAssertEqual(LibrarySwipe.trailing(media: .onPhone, isPlaying: false), [.play])
        XCTAssertEqual(LibrarySwipe.trailing(media: .onPhone, isPlaying: true), [.pause])
    }

    func testTitlesSymbolsAndConfirmations() {
        XCTAssertEqual(LibrarySwipe.removeFromLarder.symbol, "minus.circle")
        XCTAssertEqual(LibrarySwipe.markCompleted.symbol, "checkmark.circle")
        XCTAssertEqual(LibrarySwipe.download.symbol, "arrow.down.circle")
        XCTAssertEqual(LibrarySwipe.play.symbol, "play.fill")
        XCTAssertEqual(LibrarySwipe.removeFromLarder.title, "Remove from Larder")
        XCTAssertEqual(LibrarySwipe.markCompleted.title, "Mark completed")
        let id = fixture.id("a")
        XCTAssertTrue(LibrarySwipe.Confirmation.removeFromLarder(id).isDestructive)
        XCTAssertFalse(LibrarySwipe.Confirmation.markCompleted(id).isDestructive)
        XCTAssertNotEqual(LibrarySwipe.Confirmation.removeFromLarder(id).id, LibrarySwipe.Confirmation.markCompleted(id).id)
    }

    // MARK: Swipe hint

    /// Was also the no-actions, de-duplication, pause-as-play and first-seen-order hint tests: one pure function, many inputs.
    func testSwipeHintBothSidesAndOneSideOnly() {
        typealias Rows = [[LibrarySwipe]]
        let cases: [(label: String, leading: Rows, trailing: Rows, expected: String?)] = [
            ("both sides", [[.markCompleted], [.removeFromLarder]], [[.play], [.download]],
             "Swipe right: Mark completed or Remove from Larder\nSwipe left: Play or Download"),
            ("leading only", [[.markCompleted]], [], "Swipe right: Mark completed"),
            ("trailing only", [[], []], [[.download]], "Swipe left: Download"),
            ("no rows give nil", [], [], nil),
            ("empty rows give nil", [[], []], [[], []], nil),
            ("repeated actions across rows are listed once",
             [[.markCompleted], [.markCompleted], [.removeFromLarder], [.markCompleted]], [[.play], [.play], [.download], [.download]],
             "Swipe right: Mark completed or Remove from Larder\nSwipe left: Play or Download"),
            ("pause is shown as Play", [], [[.pause]], "Swipe left: Play"),
            ("pause then play de-duplicate to single Play", [], [[.pause], [.play]], "Swipe left: Play"),
            ("play then pause de-duplicate to single Play", [], [[.play], [.pause]], "Swipe left: Play"),
            ("first-seen order, remove before mark", [[.removeFromLarder], [.markCompleted]], [[.download], [.play]],
             "Swipe right: Remove from Larder or Mark completed\nSwipe left: Download or Play")
        ]
        for (label, leading, trailing, expected) in cases {
            XCTAssertEqual(LibrarySwipeHint.text(leading: leading, trailing: trailing), expected, label)
        }
    }

    // MARK: Hosted row

    /// a: downloaded and started, b: downloaded, c: not downloaded.
    private func host(onPlay: @escaping (LibraryRow) -> Void = { _ in }) async throws -> HostedView<some View> {
        try await fixture.queue(["a", "b", "c"])
        for raw in ["a", "b"] {
            try await fixture.offer(raw)
            try await fixture.cacheAudio(raw)
        }
        try await fixture.offer("c", .available)
        try await fixture.startOnMac("a")
        await fixture.model.refresh()
        return HostedView(NavigationStack { LibraryListView(model: fixture.model, onPlay: onPlay) })
    }

    private func intentCount() async throws -> Int {
        try await InMemoryLibraryTransport(deviceID: "mac", server: fixture.server).listIntents().count
    }

    /// One launch of the seeded list checks the VoiceOver actions, the swipe hint and the absence of an inline tick
    /// (was three tests, `testHostedLarderListExposesSwipeHint` and `testTheRowCarriesNoInlineCompletionTick` included).
    func testVoiceOverGetsTheSwipeActionsByName() async throws {
        let hosted = try await host()
        XCTAssertEqual(hosted.element("wilted-library-title-a")?.customActionNames, ["Play", "Mark completed", "Open episode"])
        XCTAssertEqual(hosted.element("wilted-library-title-b")?.customActionNames, ["Play", "Mark completed", "Open episode"], "downloaded but not started still offers it")
        XCTAssertEqual(hosted.element("wilted-library-title-c")?.customActionNames, ["Download", "Remove from Larder", "Open episode"])

        let hint = try XCTUnwrap(hosted.element("wilted-library-swipe-hint"))
        let label = try XCTUnwrap(hint.label)
        XCTAssertTrue(label.hasPrefix("Swipe"), "expected swipe hint label to start with 'Swipe', got '\(label)'")

        XCTAssertNil(hosted.element("wilted-library-action-done-a"), "Mark completed moved to the swipe, the detail and Now Playing")
        XCTAssertNil(hosted.element("wilted-library-action-remove-a"))
    }

    func testRemoveAndMarkCompletedAskBeforeActing() async throws {
        let hosted = try await host()
        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-title-c")).perform(customAction: "Remove from Larder"))
        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-title-a")).perform(customAction: "Mark completed"))
        hosted.settle()
        let model = fixture.model
        XCTAssertNil(model.pendingDecision(for: fixture.id("c")), "a swipe, even a full one, only opens the question")
        XCTAssertNil(model.pendingDecision(for: fixture.id("a")))
        let sent = try await intentCount()
        XCTAssertEqual(sent, 0, "nothing reached the Mac")
    }

    func testConfirmingSendsTheDecisionDownTheSharedPath() async throws {
        _ = try await host()
        let model = fixture.model
        LibrarySwipe.Confirmation.removeFromLarder(fixture.id("c")).confirmed(on: model)
        LibrarySwipe.Confirmation.markCompleted(fixture.id("a")).confirmed(on: model)
        try await fixture.eventually("both decisions are in flight") {
            model.pendingDecision(for: self.fixture.id("c")) != nil && model.pendingDecision(for: self.fixture.id("a")) != nil
        }
        let sent = try await intentCount()
        XCTAssertEqual(sent, 2)
    }

    func testDownloadActsAtOnceAndPlayHandsTheRowToThePlayer() async throws {
        var played: [String] = []
        let hosted = try await host(onPlay: { played.append($0.id.rawValue) })
        let model = fixture.model
        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-title-c")).perform(customAction: "Download"))
        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-title-b")).perform(customAction: "Play"))
        try await fixture.eventually("the download was requested") { model.mediaState(for: self.fixture.id("c")) != .available }
        XCTAssertEqual(played, ["b"])
    }

    func testARowButtonActsOnItsOwnAndDoesNotAlsoOpenTheEpisode() async throws {
        var played: [String] = []
        let hosted = try await host(onPlay: { played.append($0.id.rawValue) })
        XCTAssertTrue(try XCTUnwrap(hosted.element("wilted-library-play-b")).activate())
        hosted.settle()
        XCTAssertEqual(played, ["b"], "the row's own button plays")
        XCTAssertNil(hosted.element("wilted-library-detail-title"), "and does not also open the episode")
    }

    // MARK: Standalone held skip controls

    func testStandaloneHeldSkipButtonsNameTheirDirectionAndCurrentSkipLength() throws {
        let player = fixture.makePlayer()
        player.apply(LibraryPlaybackPreferences(defaultSpeed: 1, skipBackSeconds: 10, skipForwardSeconds: 45))
        let hosted = hostHeldSkips(player)
        let back = try XCTUnwrap(hosted.element("standalone-back"))
        let forward = try XCTUnwrap(hosted.element("standalone-forward"))
        XCTAssertTrue(back.isButton)
        XCTAssertTrue(forward.isButton)
        XCTAssertEqual(back.label, "Back 10 seconds")
        XCTAssertEqual(forward.label, "Forward 45 seconds")
        player.apply(LibraryPlaybackPreferences(defaultSpeed: 1, skipBackSeconds: 15, skipForwardSeconds: 30))
        hosted.settle()
        XCTAssertEqual(hosted.element("standalone-back")?.label, "Back 15 seconds")
        XCTAssertEqual(hosted.element("standalone-forward")?.label, "Forward 30 seconds")
    }

    func testStandaloneHeldSkipVoiceOverActivationPerformsOneShortSkip() throws {
        let player = fixture.makePlayer()
        let item = LibraryPlayer.Item(
            entryID: fixture.id("a"), title: "Title a", showTitle: "The Show",
            fileURL: fixture.scratch.appendingPathComponent("a.m4a"))
        XCTAssertTrue(player.start(item, autoplay: false))
        player.seek(to: 100)
        let hosted = hostHeldSkips(player)
        XCTAssertTrue(try XCTUnwrap(hosted.element("standalone-forward")).activate())
        hosted.settle()
        XCTAssertEqual(player.position, 100 + Double(player.skipForwardSeconds))
        XCTAssertTrue(try XCTUnwrap(hosted.element("standalone-back")).activate())
        hosted.settle()
        XCTAssertEqual(player.position, 100 + Double(player.skipForwardSeconds - player.skipBackSeconds))
        XCTAssertFalse(player.isRemoteSeeking, "VoiceOver's default action remains a short skip, not a held seek")
    }

    private func hostHeldSkips(_ player: LibraryPlayer) -> HostedView<some View> {
        HostedView(HStack {
            LibraryHeldSkipButton(player: player, direction: .backward, symbol: "gobackward.15")
                .accessibilityIdentifier("standalone-back")
            LibraryHeldSkipButton(player: player, direction: .forward, symbol: "goforward.30")
                .accessibilityIdentifier("standalone-forward")
        })
    }
}
