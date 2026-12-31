import AppKit
import SwiftUI
import Vision
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Feeds as the reader sees it: the view is hosted headlessly and its rendered text is read back, so
/// these count what is drawn, not what the source declares. SwiftUI vends no accessibility tree to a
/// hosted view with no assistive technology attached, so rendered text is the machine-readable form.
@MainActor
final class WiltedMacFeedsStructureTests: XCTestCase {
    private let arguments = ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"]
    private let tall = CGSize(width: 1_000, height: 2_000)

    private func lines(_ model: WiltedMacModel) throws -> [(text: String, top: CGFloat)] {
        try WiltedMacHeadless.recognizedLines(WiltedMacFeedsView(model: model), size: tall)
    }

    private func refreshHeaderSource() throws -> String {
        let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let start = try XCTUnwrap(source.range(of: "private var refreshHeader: some View"))
        let end = try XCTUnwrap(source.range(of: "var refreshHelp: WiltedMacHelpContent",
                                             range: start.upperBound..<source.endIndex))
        return String(source[start.lowerBound..<end.lowerBound])
    }

    private func inboxSource() throws -> String {
        let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let start = try XCTUnwrap(source.range(of: "@ViewBuilder private func inbox("))
        let end = try XCTUnwrap(source.range(of: "private var refreshHeader: some View",
                                             range: start.upperBound..<source.endIndex))
        return String(source[start.lowerBound..<end.lowerBound])
    }

    func testNextEpisodeKeepsBothDecisionButtonsUnderThePointer() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        let size = CGSize(width: 660, height: 900)
        let short = try XCTUnwrap(model.feedsEpisodeCandidates.first)
        let long = WiltedMacEpisode(
            id: "long-title-fixture", title: "Bonus episode about an unusually complicated question that takes several lines to explain",
            feedTitle: short.feedTitle, summary: "", artworkURL: nil, releasedAt: .distantPast,
            publishedAt: .distantPast, sourceDurationSeconds: 600, durationSeconds: 600,
            playbackSeconds: 0, downloadState: .notDownloaded)
        model.preferences.set(WiltedMacLarderSort.custom.rawValue, forKey: "wilted.mac.episode-list.feeds.sort")
        model.episodes = [short, long]
        model.podcastOperationMessage = nil
        let host = WiltedMacHeadless.hosted(WiltedMacFeedsView(model: model), size: size)
        defer { withExtendedLifetime(host.window) {} }
        let before = try WiltedMacHeadless.snapshot(of: host.view)
        let beforeImage = try XCTUnwrap(before.cgImage)
        let request = VNRecognizeTextRequest()
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: beforeImage).perform([request])
        // Locate the two labels in the first row, excluding the bulk-action buttons.
        let regions = try ["Keep", "Skip"].map { label in
            let first = try XCTUnwrap(request.results?.filter {
                $0.topCandidates(1).first?.string == label
            }.max { $0.boundingBox.midY < $1.boundingBox.midY }, label)
            let box = first.boundingBox
            return CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
                .applying(.init(scaleX: CGFloat(beforeImage.width), y: CGFloat(beforeImage.height)))
                .integral
        }
        model.skipFeedEpisode(short)
        await WiltedMacHeadless.drainDecisions(model)
        XCTAssertEqual(model.feedsEpisodeCandidates.map(\.id), [long.id])
        model.podcastOperationMessage = String(repeating: "A long operation status. ", count: 16)
        model.isRefreshingPodcasts = true
        model.navigationState.selectedFeedEpisodeIDs = [long.id]
        await Task.yield()
        let after = try WiltedMacHeadless.snapshot(of: host.view)
        let updated = try WiltedMacHeadless.recognizedLines(in: after)
        XCTAssertFalse(updated.contains { $0.text.contains(short.title) }, "\(updated)")
        XCTAssertTrue(updated.contains { $0.text.contains("complicated") }, "\(updated)")
        let afterImage = try XCTUnwrap(after.cgImage)
        for region in regions {
            let expected = try XCTUnwrap(beforeImage.cropping(to: region))
            let actual = try XCTUnwrap(afterImage.cropping(to: region))
            XCTAssertEqual(NSBitmapImageRep(cgImage: actual).representation(using: .png, properties: [:]),
                           NSBitmapImageRep(cgImage: expected).representation(using: .png, properties: [:]))
        }
    }

    func testRefreshUsesApprovedNativeTemplateBesideOneVisibleTitle() async throws {
        let image = try XCTUnwrap(NSImage(named: "feed-refresh-circular-arrow"))
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, CGSize(width: 20, height: 20))
        let header = try refreshHeaderSource()
        let iconStart = try XCTUnwrap(header.range(of: "Image(\"feed-refresh-circular-arrow\")"))
        let titleStart = try XCTUnwrap(header.range(of: "Text(\"Refresh\")"))
        let icon = String(header[iconStart.lowerBound..<titleStart.lowerBound])
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: "Image(\"feed-refresh-circular-arrow\")", in: header), 1)
        XCTAssertTrue(icon.contains(".frame(width: 20, height: 20)"))
        XCTAssertTrue(icon.contains(".accessibilityHidden(true)"))
        XCTAssertTrue(icon.contains("WiltedTheme.color(.wiltedLeaf, scheme: colorScheme)"))
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: "Text(\"Refresh\")", in: header), 1)
        let model = await WiltedMacHeadless.model(self, arguments)
        let shown = try lines(model).map(\.text)
        XCTAssertTrue(shown.contains { $0.contains("Refresh") }, "\(shown)")
        XCTAssertFalse(shown.contains { $0.contains("Refreshing") }, "\(shown)")
    }

    func testManualRefreshRetainsNativeBusyStatusAndCancel() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        model.isRefreshingPodcasts = true
        let shown = try lines(model).map(\.text)
        XCTAssertTrue(shown.contains { $0.contains("Refreshing") }, "\(shown)")
        XCTAssertTrue(shown.contains { $0.contains("Cancel") }, "\(shown)")
        XCTAssertFalse(shown.contains { $0.contains("Last refreshed") }, "\(shown)")
        let header = try refreshHeaderSource()
        XCTAssertTrue(header.contains("ProgressView().controlSize(.small)"))
        XCTAssertTrue(header.contains("Button(\"Cancel\") { model.cancelPodcastRefresh() }"))
    }

    func testEmptyNewEpisodesShowsOnlyItsSentence() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        XCTAssertTrue(model.feedsEpisodeCandidates.isEmpty)
        XCTAssertTrue(model.feedsOfferedArticles.isEmpty)

        let shown = try lines(model).map(\.text)
        XCTAssertTrue(shown.contains { searchableText($0).contains(searchableText("No new episodes")) }, "\(shown)")
        XCTAssertFalse(shown.contains { searchableText($0) == searchableText("New episodes") }, "\(shown)")
        XCTAssertFalse(shown.contains { searchableText($0).contains(searchableText("Sort by")) }, "\(shown)")

        let source = try inboxSource()
        let emptyBranch = try XCTUnwrap(source.range(of: "if visible.isEmpty && articles.isEmpty"))
        let contentBranch = try XCTUnwrap(source.range(of: "} else {", range: emptyBranch.upperBound..<source.endIndex))
        let emptyContent = String(source[emptyBranch.lowerBound..<contentBranch.lowerBound])
        XCTAssertFalse(emptyContent.contains("wilted-feeds-count"), emptyContent)
        XCTAssertFalse(emptyContent.contains("WiltedMacEpisodeListSortControls"), emptyContent)
    }

    func testLoadingFeedSettingsUsesOneQuietIndicatorInsteadOfRowMessages() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        addTeardownBlock { await model.close() }
        XCTAssertFalse(model.subscriptions.isEmpty)
        let board = WiltedMacFeedPolicyBoard(model: model)
        let hold = WiltedMacFeedsRefreshHold()
        board.reloadReadHookForTesting = { await hold.pause() }
        let reload = Task { await board.reload() }
        await WiltedMacHeadless.eventually("feed settings are loading") { hold.entered }
        XCTAssertTrue(board.isLoading)

        do {
            let rendered = try WiltedMacHeadless.recognizedText(
                WiltedMacFeedsView(model: model, policyBoard: board), size: tall
            ).joined(separator: " ")
            XCTAssertFalse(rendered.contains("Loading settings"), rendered)

            let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
            XCTAssertEqual(WiltedMacHeadless.occurrences(
                of: ".accessibilityIdentifier(\"wilted-feed-settings-loading\")", in: source), 1, source)
            XCTAssertTrue(source.contains("guard !model.subscriptions.isEmpty, policyBoard.loadFailureMessage == nil"), source)
            XCTAssertTrue(source.contains("return policyBoard.isLoading"), source)
        } catch {
            hold.release()
            await reload.value
            throw error
        }

        hold.release()
        await reload.value
    }

    func testRefreshKeepExplanationIsHelpRatherThanRepeatedInlineCopy() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        let view = WiltedMacFeedsView(model: model)
        let text = try WiltedMacHeadless.recognizedText(view, size: tall).joined(separator: " ")
        XCTAssertFalse(text.contains("Refresh only admits metadata"), text)
        XCTAssertFalse(text.contains("Refresh adds metadata only"), text)
        XCTAssertFalse(text.contains("Download and preparation begin"), text)
        XCTAssertTrue(text.contains("Subscriptions"), text)
        let help = try WiltedMacHeadless.recognizedText(view.refreshHelp, size: CGSize(width: 400, height: 300)).joined(separator: " ")
        XCTAssertTrue(help.contains("Refresh"), help)
        XCTAssertTrue(help.contains("Keep"), help)
    }

    private func index(of prefix: String, in lines: [(text: String, top: CGFloat)]) -> Int? {
        let needle = searchableText(prefix)
        // Vision can prepend icon glyphs and omit spaces in otherwise visible labels.
        return lines.firstIndex { searchableText($0.text).contains(needle) }
    }

    private func searchableText(_ text: String) -> String {
        String(text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber })
    }

    func testFeedsDrawsOneHeadingAndOneMessageAndLeavesUndoToTheToast() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        let episode = try XCTUnwrap(model.feedsEpisodes.first)
        model.podcastOperationMessage = "Skipped Quiet Machines."
        model.undoableSkip = episode

        let shown = try lines(model).map(\.text)
        XCTAssertEqual(shown.filter { $0.contains("New episodes") }.count, 1, "one inbox heading: \(shown)")
        XCTAssertEqual(shown.filter { $0.contains("Skipped Quiet Machines") }.count, 1, "one operation message: \(shown)")
        XCTAssertFalse(shown.contains { $0.contains("Undo") }, "Undo is the window's toast: \(shown)")
        XCTAssertFalse(shown.contains { $0.hasPrefix("Last updated") }, "the label is Last refreshed")
    }

    /// Owner report 2026-10-12: Feeds read "Last refreshed 23 hours ago" while the launch refresh ran
    /// unseen. An automatic pass shows Refreshing; Cancel stays with a manual refresh it can stop.
    func testAnAutomaticRefreshShowsRefreshingWithoutAManualCancel() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        model.automaticFeedRefreshInFlight = true

        let shown = try lines(model).map(\.text)
        XCTAssertTrue(shown.contains { $0.contains("Refreshing") }, "\(shown)")
        XCTAssertFalse(shown.contains { $0.contains("Last refreshed") }, "\(shown)")
        XCTAssertFalse(shown.contains("Cancel"), "Cancel cannot stop an automatic pass: \(shown)")
    }

    func testRenderedSectionOrderIsOperationsThenSubscriptionsThenOffTheList() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        let episode = try XCTUnwrap(model.feedsEpisodes.first)
        model.decideFeedEpisodes(.skip, episodes: [episode])
        await WiltedMacHeadless.drainDecisions(model)
        await WiltedMacHeadless.eventually("the skipped episode is off the list") { !model.skippedFeedEpisodes.isEmpty }

        let shown = try lines(model)
        let heading = try XCTUnwrap(index(of: model.feedsEpisodeCandidates.isEmpty && model.feedsOfferedArticles.isEmpty ? "Feeds" : "New episodes", in: shown), "\(shown.map(\.text))")
        let refreshed = try XCTUnwrap(index(of: "Last refreshed", in: shown), "\(shown.map(\.text))")
        let subscriptions = try XCTUnwrap(index(of: "Subscriptions", in: shown), "\(shown.map(\.text))")
        let offList = try XCTUnwrap(index(of: "Off the list", in: shown), "\(shown.map(\.text))")
        XCTAssertLessThan(heading, refreshed, "the heading, then the operation status")
        XCTAssertLessThan(refreshed, subscriptions, "active operations before subscriptions")
        XCTAssertLessThan(subscriptions, offList, "Off the list last")
        XCTAssertLessThan(shown[heading].top, shown[refreshed].top)
        XCTAssertLessThan(shown[refreshed].top, shown[subscriptions].top)
        XCTAssertLessThan(shown[subscriptions].top, shown[offList].top, "History entry renders below subscriptions")
        XCTAssertEqual(shown.map(\.text).filter { searchableText($0).contains(searchableText("Off the list")) }.count, 1)
    }

    func testPerFeedCountsExcludeRetiredAndHiddenEpisodes() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        let base = try XCTUnwrap(model.episodes.first)
        let feedID = try XCTUnwrap(model.subscriptions.first?.id)
        func extra(_ id: String, retired: Bool = false) -> WiltedMacEpisode {
            var value = WiltedMacEpisode(
                id: id, title: id, feedTitle: base.feedTitle, summary: "", artworkURL: nil,
                releasedAt: base.releasedAt, durationSeconds: 60, playbackSeconds: 0, downloadState: .completed,
                preparationState: .prepared(summary: "Ready"))
            value.feedID = feedID
            if retired { value.retiredAt = Date() }
            return value
        }
        let retired = extra("extra-retired", retired: true)
        let hidden = extra("extra-hidden")
        let shown = extra("extra-shown")
        let before = model.larderEpisodeCount(forFeedID: feedID)
        for value in [retired, hidden, shown] { model.installEpisodeForTesting(value) }
        model.hiddenEpisodeIDs.insert(hidden.id)

        XCTAssertEqual(model.larderEpisodeCount(forFeedID: feedID), before + 1,
                       "only the visible, unretired episode is counted")
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        XCTAssertTrue(model.subscriptions.allSatisfy { board.isLoaded($0.id) })
        let kept = model.episodes.filter {
            $0.feedID == feedID && $0.removalKind == nil && model.podcastQueueIDs.contains($0.id)
        }.count
        XCTAssertEqual(board.keptCount(forFeed: feedID), kept)
        let text = try WiltedMacHeadless.recognizedText(
            WiltedMacFeedsView(model: model, policyBoard: board), size: tall).joined(separator: " ")
        XCTAssertTrue(text.contains("\(kept) kept"), text)
        XCTAssertTrue(text.contains("No limit"), text)
        XCTAssertTrue(text.contains("0 waiting for space"), text)
        XCTAssertFalse(text.contains("Loading settings"), text)
    }

    /// Capacity follows committed Keep/Skip/removal, while raw feed metadata retains all three records.
    func testCapacityRendersCommittedKeepRetirementAndDismissalExcludingRawMetadataCount() async throws {
        let fixture = try await WiltedMacCapacityCountFixture.make(self, autoKeep: .off)
        let model = fixture.model
        try await fixture.assertRendered(kept: 1, waiting: 0, ocr: false)
        let added = try XCTUnwrap(model.feedsEpisodes.first { $0.id == fixture.ids[1] })
        model.decideFeedEpisodes(.keep, episodes: [added])
        await WiltedMacHeadless.drainDecisions(model)
        await model.refreshPodcastQueueState()
        XCTAssertTrue(model.podcastQueueIDs.contains(added.id))
        try await fixture.assertRendered(kept: 2, waiting: 0, ocr: false)
        let retired = try XCTUnwrap(model.episodes.first { $0.id == fixture.ids[0] })
        model.decideFeedEpisodes(.skip, episodes: [retired])
        await WiltedMacHeadless.drainDecisions(model)
        await model.refreshPodcastQueueState()
        XCTAssertEqual(model.episodes.first { $0.id == retired.id }?.removalKind, .retired)
        XCTAssertFalse(model.larderVisibleEpisodes.contains { $0.id == retired.id })
        try await fixture.assertRendered(kept: 1, waiting: 0, ocr: false)
        let dismissed = try XCTUnwrap(model.episodes.first { $0.id == added.id })
        model.removeEpisode(dismissed)
        await WiltedMacHeadless.drainDecisions(model)
        await model.refreshPodcastQueueState()
        XCTAssertFalse(model.podcastQueueIDs.contains(dismissed.id), "assert after the durable removal, not the optimistic hide")
        XCTAssertFalse(model.larderVisibleEpisodes.contains { $0.id == dismissed.id })
        try await fixture.assertRendered(kept: 0, waiting: 0)
    }

    func testKeepIsFilledAndSkipIsOutlined() throws {
        let components = try WiltedMacHeadless.viewSource("WiltedMacFeedsComponents.swift")
        XCTAssertTrue(components.contains(".buttonStyle(.borderedProminent)"), "Keep is the filled answer")
        XCTAssertTrue(components.contains(".buttonStyle(WiltedMacOutlinedButtonStyle())"), "Skip is outlined")
        XCTAssertTrue(components.contains("strokeBorder(leaf, lineWidth: 1)"))
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: ".buttonStyle(.bordered)", in: components), 0)
    }

    func testDownloadedFilterWithNothingDownloadedExplainsItself() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        model.larderFilter = .downloaded
        XCTAssertTrue(model.larderEpisodes(in: .downloaded).isEmpty)
        let lines = try WiltedMacHeadless.recognizedLines(
            WiltedMacLarderView(model: model, paneMode: .side), size: CGSize(width: 1_000, height: 1_200))
        let text = lines.map(\.text)
        let copy = try XCTUnwrap(text.firstIndex { $0.contains("Downloaded audio is empty") }, "\(text)")
        XCTAssertTrue(text.prefix(copy).contains { $0.hasPrefix("Downloaded") }, "\(text)")
        XCTAssertTrue(text.contains { $0.contains("Show Ready") }, "\(text)")
    }

    func testWaitingGroupsRemainReachableWithoutClutteringReadyOrMatchingSearches() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"])
        let larder = WiltedMacLarderView(model: model, paneMode: .bottom)
        let compact = try WiltedMacHeadless.recognizedText(larder, size: CGSize(width: 740, height: 700))
        XCTAssertTrue(compact.contains { $0.contains("Work") }, "\(compact)")
        XCTAssertEqual(model.queuePresentation.workCount, 0)
        let bitmap = try WiltedMacHeadless.render(
            larder.workPopover(model.queuePresentation).padding(24).background(Color.white),
            size: CGSize(width: WiltedTheme.scaled(384, scale: model.textScale) + 48, height: 448), scale: 2)
        let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: bitmap.size))
        attachment.name = "compact-work-empty"
        attachment.lifetime = .keepAlways
        add(attachment)
        let work = try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true).map(\.text)
        XCTAssertFalse(work.contains { $0.contains("Download all") || $0.contains("Prepare all") }, "\(work)")
        XCTAssertTrue(work.contains { $0.contains("Needs preparation") }, "\(work)")
        XCTAssertTrue(work.contains { $0.contains("Not downloaded") }, "\(work)")
        model.librarySearchQuery = try XCTUnwrap(model.larderFilteredItems.first?.title)
        let searched = try WiltedMacHeadless.recognizedText(larder, size: CGSize(width: 740, height: 700))
        XCTAssertFalse(searched.contains { $0.contains("No episode is in this group") })
    }

    /// Owner report 2026-10-12: every Feeds visit drew "Capacity loading" for a second or two, because
    /// the board was Feeds' own state and left with it. The root's state now holds the one board.
    func testRootOwnsTheFeedPolicyBoardEveryFeedsVisitShares() throws {
        let root = try WiltedMacHeadless.viewSource("WiltedMacRootView.swift")
        XCTAssertEqual(WiltedMacHeadless.occurrences(
            of: "@State private var feedPolicyBoard: WiltedMacFeedPolicyBoard", in: root), 1,
                       "the root's state holds the board for the window's life")
        XCTAssertEqual(WiltedMacHeadless.occurrences(
            of: "_feedPolicyBoard = State(initialValue: WiltedMacFeedPolicyBoard(model: model))", in: root), 1)
        XCTAssertEqual(WiltedMacHeadless.occurrences(
            of: "WiltedMacFeedsView(model: model, policyBoard: feedPolicyBoard)", in: root), 1,
                       "Feeds draws the root's board")
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: "WiltedMacFeedsView(model: model)", in: root), 0,
                       "no Feeds visit builds a board of its own")
    }

    func testFeedsLarderAndAllShowsRouteTheSameFeedIDToShowSettings() throws {
        let feeds = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let larderRows = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        let larder = try WiltedMacHeadless.viewSource("WiltedMacLarderView.swift")
        let settings = try WiltedMacHeadless.viewSource("WiltedMacAdFindingSettingsView.swift")

        XCTAssertTrue(feeds.contains(".showSettings(subscription.id)"), feeds)
        XCTAssertTrue(larderRows.contains("showSettingsAction(feedID: episode.feedID)"), larderRows)
        XCTAssertTrue(larder.contains("presentedShowSettings = LarderShowSettingsPresentation(feedID: feedID)"), larder)
        XCTAssertTrue(settings.contains(".showSettings(subscription.id)"), settings)
        for source in [feeds, larder, settings] {
            XCTAssertTrue(source.contains("WiltedMacShowSettingsView("), source)
        }
    }

    /// A revisit is a fresh Feeds view over the board the first visit loaded. It draws that capacity
    /// while the revisit's own background refresh is still reading, rather than "Capacity loading".
    func testRevisitDrawsCachedCapacityWhileTheSharedBoardRefreshes() async throws {
        let model = await WiltedMacHeadless.model(self, arguments)
        addTeardownBlock { await model.close() }
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        XCTAssertFalse(model.subscriptions.isEmpty)
        XCTAssertTrue(model.subscriptions.allSatisfy { board.isLoaded($0.id) })

        let hold = WiltedMacFeedsRefreshHold()
        board.reloadReadHookForTesting = { await hold.pause() }
        let refresh = Task { await board.reload() }
        await WiltedMacHeadless.eventually("the revisit's refresh is reading") { hold.entered }
        XCTAssertTrue(board.isLoading)
        let text: String
        do {
            text = try WiltedMacHeadless.recognizedText(
                WiltedMacFeedsView(model: model, policyBoard: board), size: tall).joined(separator: " ")
        } catch {
            hold.release()
            await refresh.value
            throw error
        }
        hold.release()
        await refresh.value
        XCTAssertFalse(text.contains("Loading settings"), text)
        XCTAssertTrue(text.contains("kept"), text)
        await WiltedMacHeadless.eventually("the refresh settles") { !board.isLoading }
        XCTAssertTrue(model.subscriptions.allSatisfy { board.isLoaded($0.id) })
    }
}

/// Holds a board's refresh at its read so a render can land while the refresh is in flight.
@MainActor
private final class WiltedMacFeedsRefreshHold {
    private(set) var entered = false
    private var released = false

    func pause() async {
        entered = true
        // A cancelled sleep throws at once; stop waiting then rather than spin on the main actor.
        while !released && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func release() { released = true }
}

/// A real store-backed capacity snapshot shared by the count regressions; no fabricated board state.
@MainActor
struct WiltedMacCapacityCountFixture {
    let model: WiltedMacModel
    let feedID: String
    let ids: [String]

    static func make(_ test: XCTestCase, autoKeep: FeedAutomationOverride) async throws -> Self {
        let feedURL = URL(string: "https://fixtures.example.test/capacity.xml")!
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let ids = try (0..<3).map { index in
            try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: "capacity-episode-\(index)",
                enclosureURL: URL(string: "https://fixtures.example.test/\(index).mp3")!)
        }
        let timestamp = Timestamp(Date(timeIntervalSince1970: 1_700_000_000))
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: test.wiltedTemporaryDirectory("capacity-counts"),
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Capacity Feed", createdAt: timestamp))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: timestamp))
                for (index, id) in ids.enumerated() {
                    try await store.save(episode: try PodcastEpisode(
                        itemID: id, feedID: feedID, feedURL: feedURL, rssGUID: "capacity-episode-\(index)",
                        title: "Capacity episode \(index)", publishedTime: Timestamp(timestamp.date.addingTimeInterval(Double(index))),
                        enclosureURL: URL(string: "https://fixtures.example.test/\(index).mp3")!,
                        enclosureMediaType: "audio/mpeg", createdAt: timestamp))
                }
                try await store.replacePodcastQueue(try PodcastQueueState(episodeIDs: [ids[0]], currentEpisodeID: nil))
                try await store.save(episodeDecision: .init(
                    episodeID: ids[0], decision: .keep, source: .manual, decidedAt: timestamp))
                try await store.save(feedAutomationPolicy: .init(
                    autoKeep: autoKeep, autoDownload: .off, autoPrepare: .off, keptLimit: .explicit(2)), for: feedID)
                return store
            }, preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        test.addTeardownBlock { await model.close() }
        XCTAssertEqual(model.startupState, .ready, "the seeded store must finish real bootstrap")
        let store = try XCTUnwrap(model.store, "bootstrap must publish the seeded store")
        let snapshot = try await store.podcastLibrarySnapshot()
        XCTAssertEqual(Set(snapshot.episodes.map(\.itemID)), Set(ids))
        XCTAssertEqual(Set(model.episodes.map(\.id)), Set(ids.map(\.rawValue)),
                       "real bootstrap must load the seeded episodes before capacity reload")
        return Self(model: model, feedID: feedID.rawValue, ids: ids.map(\.rawValue))
    }

    /// Checks the board's counts and the capacity label each time; `ocr` also reads the whole Feeds view
    /// at the largest text size, which is the slow part, so a multi-step test reads it once at the end.
    func assertRendered(
        kept: Int, waiting: Int, ocr: Bool = true, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        XCTAssertEqual(model.startupState, .ready, file: file, line: line)
        _ = try XCTUnwrap(model.store, "capacity reload requires a booted real store", file: file, line: line)
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        XCTAssertTrue(board.isLoaded(feedID), file: file, line: line)
        XCTAssertEqual(board.keptCount(forFeed: feedID), kept, file: file, line: line)
        XCTAssertEqual(board.waitingEpisodes(forFeed: feedID).count, waiting, file: file, line: line)
        XCTAssertEqual(model.subscriptions.first { $0.id == feedID }?.episodeCount, 3, "raw snapshot retains every metadata row", file: file, line: line)
        let subscription = try XCTUnwrap(model.subscriptions.first { $0.id == feedID }, file: file, line: line)
        let capacity = WiltedMacFeedCapacityLabel(board: board, subscription: subscription).renderedLabel
        XCTAssertEqual(capacity, "\(kept) of 2 kept · \(waiting) waiting for space", file: file, line: line)
        guard ocr else { return }
        let text = try WiltedMacHeadless.recognizedText(
            WiltedMacFeedsView(model: model, policyBoard: board).environment(\.wiltedTextScale, .largest),
            size: CGSize(width: 1000, height: 2000)).joined(separator: " ")
        XCTAssertTrue(text.contains("of 2 kept"), text, file: file, line: line)
        XCTAssertTrue(text.contains("\(waiting) waiting for space"), text, file: file, line: line)
        XCTAssertFalse(text.contains("3 of 2 kept"), "raw snapshot count must never masquerade as kept capacity: \(text)", file: file, line: line)
        XCTAssertFalse(text.contains("Loading settings"), text, file: file, line: line)
    }
}
