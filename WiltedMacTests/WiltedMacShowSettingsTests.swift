import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacShowSettingsTests: XCTestCase {
    func testPodcastSettingsShowEveryPodcastControlAndItsDefaultOnce() async throws {
        let expected: [WiltedMacShowSettingsView.Section: [String]] = [
            .newEpisodes: ["New episodes", "Auto keep", "Auto download", "Auto prepare",
                           "Kept limit", "Default:", "Same as default",
                           "Keeps new episodes from this show after a feed refresh",
                           "Downloads audio after new episodes are kept",
                           "Prepares downloaded audio for playback",
                           "Limits how many episodes are kept from this show"],
            .playback: ["Playback", "Playback speed", "Default:"],
            .ads: ["Ads", "Remove ads", "Remove the show's own promotion", "Send this show for ad finding"],
            .type: ["Type"], .details: ["Details"],
        ]
        let text = try WiltedMacShowSettingsView.Section.allCases.map { section in
            let shown = try baseSectionLines(isArticle: false, section).joined(separator: " ")
            for label in try XCTUnwrap(expected[section]) {
                XCTAssertTrue(shown.contains(label), "Expected \(label) in \(shown)")
            }
            return shown
        }.joined(separator: " ")
        for label in ["Auto keep", "Auto download", "Auto prepare", "Kept limit", "Remove ads"] {
            XCTAssertEqual(WiltedMacHeadless.occurrences(of: label, in: text), 1, "\(label) in \(text)")
        }
        XCTAssertFalse(text.contains("This show has no ads"), text)
        XCTAssertFalse(text.contains("Use global"), text)
    }

    func testRenderedSectionsHaveRowsInDefaultOrderForBothFeedKinds() throws {
        let headings = ["New episodes", "Playback", "Ads", "Type", "Details"]
        for isArticle in [false, true] {
            let lines = try WiltedMacShowSettingsView.Section.allCases.flatMap {
                try baseSectionLines(isArticle: isArticle, $0)
            }
            let sections = lines.indices.filter { headings.contains(lines[$0]) }
            let expected = isArticle
                ? ["New episodes", "Type", "Details"]
                : ["New episodes", "Playback", "Ads", "Type", "Details"]
            XCTAssertEqual(sections.map { lines[$0] }, expected)
            let rows = ["New episodes": "Auto keep", "Playback": "Playback speed", "Ads": "Remove ads",
                        "Type": isArticle ? "Articles" : "Podcast", "Details": "Source URL"]
            for (start, end) in zip(sections, sections.dropFirst() + [lines.endIndex]) {
                let row = try XCTUnwrap(rows[lines[start]])
                XCTAssertTrue(lines[(start + 1)..<end].contains { $0.contains(row) }, "Missing \(row) under \(lines[start])")
            }
        }
    }

    func testShowTypeAppearsOnceWithoutRepeatingItAsADefault() throws {
        for isArticle in [false, true] {
            let type = try baseSectionLines(isArticle: isArticle, .type).joined(separator: " ")
            let expectedType = isArticle ? "Articles" : "Podcast"

            XCTAssertEqual(WiltedMacHeadless.occurrences(of: expectedType, in: type), 1, type)
            XCTAssertFalse(type.contains("Default: \(expectedType)"), type)
        }
    }

    func testAllShowsPageUsesOnlyPodcastSubscriptions() throws {
        let podcast = try makeFixture(isArticle: false)
        let article = try makeFixture(isArticle: true).subscription
        podcast.model.subscriptions = [article, podcast.subscription]
        let page = WiltedMacAdFindingSettingsView(model: podcast.model, board: podcast.board).allShowsPage
        let text = try WiltedMacHeadless.recognizedText(page).joined(separator: " ")
        XCTAssertTrue(text.contains(podcast.subscription.title), text)
        XCTAssertFalse(text.contains(article.title), text)
    }

    func testArticleSettingsShowHeadlinesOnlyWithoutPodcastOnlyControls() async throws {
        let text = try WiltedMacShowSettingsView.Section.allCases.flatMap {
            try baseSectionLines(isArticle: true, $0)
        }.joined(separator: " ")

        XCTAssertTrue(text.contains("Keep/Skip inbox"), text)
        XCTAssertTrue(text.contains("Auto keep"), text)
        XCTAssertTrue(text.contains("Auto prepare"), text)
        XCTAssertTrue(text.contains("Kept limit"), text)
        for label in ["Auto download", "Remove ads", "Remove the show's own promotion", "Send this show for ad finding"] {
            XCTAssertFalse(text.contains(label), "\(label) in \(text)")
        }
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: "Headlines only", in: text), 1, text)
    }

    func testHeadlinesOnlyHidesInboxControlsUntilSwitchedOff() throws {
        let fixture = try makeFixture(isArticle: true)
        XCTAssertTrue(fixture.board.setNews(true, for: fixture.feedID))
        let headlines = try rendered(fixture)
        XCTAssertTrue(headlines.contains("Headlines only"), headlines)
        XCTAssertTrue(headlines.contains("Keep/Skip inbox"), headlines)
        let inboxControls = ["New episodes", "Auto keep", "Auto prepare", "Kept limit", "Match rules"]
        for label in inboxControls {
            XCTAssertFalse(headlines.contains(label), "\(label) in \(headlines)")
        }

        XCTAssertTrue(fixture.board.setNews(false, for: fixture.feedID))
        let articles = try rendered(fixture)
        for label in inboxControls {
            XCTAssertTrue(articles.contains(label), "\(label) missing from \(articles)")
        }
    }

    func testExplicitChoiceEqualToGlobalDefaultStillCountsAndResetRestoresInheritance() throws {
        let fixture = try makeFixture(isArticle: false)
        let defaultAutoPrepare = fixture.board.model.automationSettings.feedAutomationDefaults.autoPrepare
        XCTAssertTrue(defaultAutoPrepare)
        XCTAssertEqual(fixture.board.explicitOverrideCount(for: fixture.feedID), 0)

        XCTAssertTrue(fixture.board.update(fixture.feedID, autoPrepare: .on))
        XCTAssertEqual(fixture.board.resolved(for: fixture.feedID).autoPrepare, defaultAutoPrepare)
        XCTAssertEqual(fixture.board.explicitOverrideCount(for: fixture.feedID), 1)

        fixture.board.reset(.autoPrepare, for: fixture.feedID)
        XCTAssertEqual(fixture.board.policy(for: fixture.feedID).autoPrepare, .useGlobal)
        XCTAssertEqual(fixture.board.explicitOverrideCount(for: fixture.feedID), 0)
    }

    func testResetAllReturnsShowSettingsToDefaultsAndRemovesAdFreeCustomValue() throws {
        let fixture = try makeFixture(isArticle: false)
        XCTAssertTrue(fixture.board.update(
            fixture.feedID, autoKeep: .on, autoDownload: .on, autoPrepare: .off, keptLimit: .explicit(3)
        ))
        XCTAssertTrue(fixture.board.setAdFree(true, for: fixture.feedID))
        XCTAssertTrue(fixture.board.setRemoveSelfPromotion(true, for: fixture.feedID))
        XCTAssertGreaterThan(fixture.board.explicitOverrideCount(for: fixture.feedID), 0)

        fixture.board.resetAllOverrides(for: fixture.feedID)

        XCTAssertEqual(fixture.board.policy(for: fixture.feedID), FeedAutomationPolicy())
        XCTAssertFalse(fixture.board.isAdFree(fixture.feedID))
        XCTAssertFalse(fixture.board.removesSelfPromotion(fixture.feedID))
        XCTAssertEqual(fixture.board.explicitOverrideCount(for: fixture.feedID), 0)
        let text = try rendered(fixture)
        XCTAssertFalse(text.contains("This show is already ad-free"), text)
    }

    /// Both ways of dropping the per-show ad removal revoke ad-finding consent first: the reset action and
    /// choosing "same as default" (override off). Each case gets its own fixture.
    func testResettingRemoveAdsRevokesConsentBeforeRemovingAnAdFreeProtection() throws {
        let actions: [(label: String, act: (WiltedMacFeedPolicyBoard, String) -> Void)] = [
            ("reset", { $0.reset(.removeAds, for: $1) }),
            ("same as default", { $0.setRemoveAdsOverride(false, for: $1) }),
        ]
        for action in actions {
            let fixture = try makeFixture(isArticle: false, hasProviderKey: true)
            let labeller = AdLabellerPreferences(preferences: fixture.model.preferences)
            labeller.isEnabled = true
            XCTAssertTrue(fixture.board.setAdFree(true, for: fixture.feedID), action.label)
            XCTAssertTrue(fixture.board.setSendForAdFinding(true, for: fixture.feedID), action.label)
            XCTAssertEqual(fixture.model.automationSettings.removeAds, true, action.label)

            action.act(fixture.board, fixture.feedID)

            XCTAssertFalse(fixture.board.isAdFree(fixture.feedID), action.label)
            XCTAssertFalse(fixture.board.sendsForAdFinding(fixture.feedID), action.label)
            XCTAssertEqual(fixture.board.adRoute(for: fixture.feedID), .notSent(.notConfirmed), action.label)
        }
    }

    func testResettingRemoveAdsWithGlobalRemovalOffPreservesSeparateConsent() throws {
        let fixture = try makeFixture(isArticle: false, hasProviderKey: true)
        fixture.model.updateAutomationSettings { settings in
            WiltedAutomationSettings(
                refreshPolicy: settings.refreshPolicy, downloadPolicy: settings.downloadPolicy,
                processingPolicy: settings.processingPolicy, transcriptPolicy: settings.transcriptPolicy,
                removeAds: false, autoAddPreparedToLarder: settings.autoAddPreparedToLarder,
                downloadEverythingOnLarder: settings.downloadEverythingOnLarder,
                prepareEverythingDownloaded: settings.prepareEverythingDownloaded,
                initialEpisodeMetadataCount: settings.initialEpisodeMetadataCount,
                autoKeepNewEpisodes: settings.autoKeepNewEpisodes, keptLimitPerFeed: settings.keptLimitPerFeed
            )
        }
        let labeller = AdLabellerPreferences(preferences: fixture.model.preferences)
        labeller.isEnabled = true
        XCTAssertTrue(fixture.board.setAdFree(true, for: fixture.feedID))
        XCTAssertTrue(fixture.board.setSendForAdFinding(true, for: fixture.feedID))

        fixture.board.reset(.removeAds, for: fixture.feedID)

        XCTAssertFalse(fixture.board.isAdFree(fixture.feedID))
        XCTAssertTrue(fixture.board.sendsForAdFinding(fixture.feedID))
        XCTAssertEqual(fixture.board.adRoute(for: fixture.feedID), .notSent(.adRemovalOff))
    }

    private struct Fixture {
        let model: WiltedMacModel
        let board: WiltedMacFeedPolicyBoard
        let subscription: WiltedMacSubscription
        var feedID: String { subscription.id }
    }

    private func makeFixture(isArticle: Bool, hasProviderKey: Bool = false) throws -> Fixture {
        let feedURL = URL(string: isArticle ? "https://feeds.example.test/articles.xml" : "https://feeds.example.test/show.xml")!
        let feedID = try (isArticle
            ? ItemID.articleFeed(canonicalFeedURL: feedURL)
            : ItemID.derivePodcastFeed(from: feedURL)).rawValue
        let subscription = WiltedMacSubscription(
            id: feedID, title: isArticle ? "Article Feed" : "Settings Show", feedURL: feedURL,
            episodeCount: 0, subscribedAt: Date(timeIntervalSince1970: 1_700_000_000), enabled: true
        )
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("show-settings"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.subscriptions = [subscription]
        let board = WiltedMacFeedPolicyBoard(model: model, hasProviderKey: { hasProviderKey })
        board.loadForPreview(feedID: feedID, isArticleFeed: isArticle, isNews: false)
        return Fixture(model: model, board: board, subscription: subscription)
    }

    /// The recognized lines of one section of an untouched fixture, read once per feed kind and section
    /// for the whole class. Tests that change policy state render their own fixture instead.
    private static var baseSectionLines: [String: [String]] = [:]

    private func baseSectionLines(
        isArticle: Bool, _ section: WiltedMacShowSettingsView.Section
    ) throws -> [String] {
        let key = "\(isArticle) \(section)"
        if let cached = Self.baseSectionLines[key] { return cached }
        let fixture = try makeFixture(isArticle: isArticle)
        let view = WiltedMacShowSettingsView(
            model: fixture.model, board: fixture.board, subscription: fixture.subscription
        )
        let lines = try WiltedMacHeadless.showSectionText(view, section)
        Self.baseSectionLines[key] = lines
        return lines
    }

    private func rendered(_ fixture: Fixture) throws -> String {
        try renderedLines(fixture).joined(separator: " ")
    }

    private func renderedLines(_ fixture: Fixture) throws -> [String] {
        let view = WiltedMacShowSettingsView(
            model: fixture.model, board: fixture.board, subscription: fixture.subscription
        )
        return try WiltedMacShowSettingsView.Section.allCases.flatMap {
            try WiltedMacHeadless.showSectionText(view, $0)
        }
    }
}
