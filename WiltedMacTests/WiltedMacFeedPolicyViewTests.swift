import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Per-feed automation settings and the Settings defaults they inherit. The model runs against a
/// temporary library; the views are hosted headlessly and read back as rendered text.
@MainActor
final class WiltedMacFeedPolicyViewTests: XCTestCase {
    private let feedURL = URL(string: "https://feeds.example.test/policy.xml")!

    private struct Spec {
        let guid: String
        let day: Int
        var title: String { "Episode \(guid)" }
        var enclosureURL: URL { URL(string: "https://media.example.test/\(guid).mp3")! }
        var published: Date { Date(timeIntervalSince1970: 1_704_000_000 + Double(day) * 86_400) }
    }

    private struct Fixture {
        let model: WiltedMacModel
        let directory: URL
        let preferences: UserDefaults
        let feedID: ItemID
        let ids: [String: String]
        var feed: String { feedID.rawValue }
    }

    // MARK: Done when 1: each control persists, and the summary is the resolved policy

    func testEachControlChoicePersistsThroughAFreshModelAndTheSummaryIsTheResolvedPolicy() async throws {
        let fixture = try await makeFixture()
        let board = WiltedMacFeedPolicyBoard(model: fixture.model)
        await board.reload()
        XCTAssertTrue(board.isLoaded(fixture.feed))
        XCTAssertEqual(board.policy(for: fixture.feed), FeedAutomationPolicy(), "a feed starts on Use global")

        XCTAssertTrue(board.update(fixture.feed, autoKeep: .on))
        XCTAssertTrue(board.update(fixture.feed, autoDownload: .off))
        XCTAssertTrue(board.update(fixture.feed, autoPrepare: .on))
        XCTAssertTrue(board.update(fixture.feed, keptLimit: .explicit(3)))
        await board.settle()
        let chosen = FeedAutomationPolicy(
            autoKeep: .on, autoDownload: .off, autoPrepare: .on, keptLimit: .explicit(3)
        )
        XCTAssertEqual(board.policy(for: fixture.feed), chosen)

        await fixture.model.close()
        let relaunched = try await relaunch(fixture)
        let freshBoard = WiltedMacFeedPolicyBoard(model: relaunched)
        await freshBoard.reload()
        XCTAssertEqual(freshBoard.policy(for: fixture.feed), chosen, "every choice survived a fresh model")

        let resolved = chosen.resolved(using: EpisodeAdmissionService.globalDefaults(relaunched.automationSettings))
        XCTAssertEqual(resolved, .init(autoKeep: true, autoDownload: false, autoPrepare: true, keptLimit: 3))
        XCTAssertEqual(freshBoard.summary(for: fixture.feed), WiltedFeedAutomationSummary.rows(resolved))
        XCTAssertEqual(
            freshBoard.summary(for: fixture.feed).map { "\($0.label)=\($0.value)" },
            ["Auto keep=On", "Auto download=Off", "Auto prepare=On", "Kept limit=3 episodes"]
        )

        // Back to Use global: the stored choice is the inheritance, and the summary follows the global value.
        for change in [
            { freshBoard.update(fixture.feed, autoKeep: .useGlobal) },
            { freshBoard.update(fixture.feed, autoDownload: .useGlobal) },
            { freshBoard.update(fixture.feed, autoPrepare: .useGlobal) },
            { freshBoard.update(fixture.feed, keptLimit: .useGlobal) },
        ] { XCTAssertTrue(change()) }
        await freshBoard.settle()
        await relaunched.close()
        let third = try await relaunch(fixture)
        let thirdBoard = WiltedMacFeedPolicyBoard(model: third)
        await thirdBoard.reload()
        XCTAssertEqual(thirdBoard.policy(for: fixture.feed), FeedAutomationPolicy())
        XCTAssertEqual(
            thirdBoard.summary(for: fixture.feed).map { "\($0.label)=\($0.value)" },
            ["Auto keep=Off", "Auto download=Off", "Auto prepare=On", "Kept limit=No limit"]
        )
        third.updateAutomationSettings { settings in
            WiltedAutomationSettings(
                refreshPolicy: settings.refreshPolicy, downloadPolicy: settings.downloadPolicy,
                processingPolicy: .manual, transcriptPolicy: settings.transcriptPolicy,
                removeAds: settings.removeAds, autoAddPreparedToLarder: settings.autoAddPreparedToLarder,
                downloadEverythingOnLarder: false, prepareEverythingDownloaded: false
            )
        }
        XCTAssertEqual(
            thirdBoard.summary(for: fixture.feed).first { $0.label == "Auto prepare" }?.value, "Off",
            "Use global follows the Settings value, not a copy of it"
        )
    }

    func testAKeptLimitBelowOneIsRejectedAndNothingIsStored() async throws {
        let fixture = try await makeFixture()
        let board = WiltedMacFeedPolicyBoard(model: fixture.model)
        await board.reload()
        XCTAssertFalse(board.update(fixture.feed, keptLimit: .explicit(0)))
        XCTAssertFalse(board.update(fixture.feed, keptLimit: .explicit(-2)))
        await board.settle()
        XCTAssertEqual(board.policy(for: fixture.feed).keptLimit, .useGlobal)
        let store = try XCTUnwrap(fixture.model.store)
        let stored = try await store.feedAutomationPolicy(for: fixture.feedID)
        XCTAssertEqual(stored, FeedAutomationPolicy())
    }

    func testPolicyViewHostsTheResolvedSummaryAndTheFourControls() async throws {
        let fixture = try await makeFixture(
            policy: FeedAutomationPolicy(autoKeep: .on, autoDownload: .on, autoPrepare: .off, keptLimit: .explicit(4))
        )
        let board = WiltedMacFeedPolicyBoard(model: fixture.model)
        await board.reload()
        let subscription = try XCTUnwrap(fixture.model.subscriptions.first { $0.id == fixture.feed })
        let content = WiltedMacShowSettingsView(model: fixture.model, board: board, subscription: subscription)
        let shown = try WiltedMacHeadless.recognizedText(
            content,
            size: CGSize(width: 900, height: 1_600)
        ).joined(separator: "\n")

        for label in ["Auto keep", "Auto download", "Auto prepare", "Kept limit"] {
            XCTAssertTrue(shown.contains(label), "\(label) in \(shown)")
        }
        let resolved = board.resolved(for: fixture.feed)
        XCTAssertEqual(resolved, .init(autoKeep: true, autoDownload: true, autoPrepare: false, keptLimit: 4))
        XCTAssertFalse(shown.contains("Resolved now"), shown)
        XCTAssertFalse(shown.contains("Processing is set to Manual"), shown)
        XCTAssertTrue(shown.split { $0.isWhitespace }.contains("4"), shown)
        XCTAssertTrue(shown.contains("episodes"), shown)
        XCTAssertTrue(shown.contains("Same as default") || shown.contains("On"), shown)
    }

    func testSettingsShowsTheGlobalDefaultsEveryUseGlobalFeedInherits() async throws {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        model.settingsSection = .newEpisodes
        let shown = try WiltedMacHeadless.recognizedText(
            WiltedMacSettingsView(model: model), size: CGSize(width: 900, height: 2_200)
        ).joined(separator: "\n")
        XCTAssertTrue(shown.contains("Feed defaults"), shown)
        let defaults = model.automationSettings.feedAutomationDefaults
        XCTAssertEqual(
            defaults, EpisodeAdmissionService.globalDefaults(model.automationSettings),
            "Settings shows exactly the defaults admission resolves against"
        )
        let rows = WiltedFeedAutomationSummary.globalRows(model.automationSettings)
        XCTAssertEqual(rows, WiltedFeedAutomationSummary.rows(FeedAutomationPolicy().resolved(using: defaults)))
        XCTAssertEqual(rows.map(\.label), ["Auto keep", "Auto download", "Auto prepare", "Kept limit"])
        // Read the controls on their own: in the full page, Vision misreads the menu picker's
        // "No limit" whenever an unrelated card moves it to a different pixel offset.
        let controls = try WiltedMacHeadless.recognizedText(
            WiltedMacGlobalFeedDefaultsControls(model: model), size: CGSize(width: 600, height: 320)
        )
        XCTAssertTrue(controls.contains { $0.contains("No limit") }, "\(controls)")
    }

    // MARK: Done when 2: waiting episodes on Feeds, and a label on every new control

    func testHostedFeedsViewListsEpisodesWaitingForSpaceAndTheProtectionNote() async throws {
        let fixture = try await makeFixture(
            policy: FeedAutomationPolicy(autoKeep: .on, keptLimit: .explicit(2)),
            kept: [Spec(guid: "k", day: 0)],
            undecided: [Spec(guid: "a", day: 1), Spec(guid: "b", day: 2), Spec(guid: "c", day: 3)]
        )
        let board = WiltedMacFeedPolicyBoard(model: fixture.model)
        await board.reload()

        // One slot is open, so the oldest would be kept next; the two newer wait, in feed order.
        let waiting = board.waitingEpisodes(forFeed: fixture.feed)
        XCTAssertEqual(waiting.map(\.id), [fixture.ids["b"]!, fixture.ids["c"]!])

        let shown = try WiltedMacHeadless.recognizedText(
            WiltedMacFeedsView(model: fixture.model, policyBoard: board),
            size: CGSize(width: 1_000, height: 2_000)
        )
        XCTAssertEqual(shown.filter { $0.caseInsensitiveCompare("Waiting for space") == .orderedSame }.count, 2, "\(shown)")
        for title in ["Episode b", "Episode c"] {
            XCTAssertTrue(shown.contains { $0.contains(title) }, "\(title) in \(shown)")
        }
        XCTAssertEqual(shown.filter { $0.contains("never removes") }.count, 1, "the note is printed once: \(shown)")
        XCTAssertTrue(shown.joined(separator: " ").contains("part-heard"), shown.joined(separator: " "))
        let queue = fixture.model.podcastQueueIDs
        XCTAssertEqual(queue, [fixture.ids["k"]!], "the kept episode is untouched")
    }

    func testNothingWaitsWithoutAutoKeepOrWithoutALimit() async throws {
        let undecided = [Spec(guid: "a", day: 1), Spec(guid: "b", day: 2)]
        for policy in [
            FeedAutomationPolicy(autoKeep: .off, keptLimit: .explicit(1)),
            FeedAutomationPolicy(autoKeep: .on, keptLimit: .useGlobal),
            FeedAutomationPolicy(),
        ] {
            let fixture = try await makeFixture(policy: policy, kept: [Spec(guid: "k", day: 0)], undecided: undecided)
            let board = WiltedMacFeedPolicyBoard(model: fixture.model)
            await board.reload()
            XCTAssertTrue(board.waitingEpisodes(forFeed: fixture.feed).isEmpty, "\(policy)")
            let shown = try WiltedMacHeadless.recognizedText(
                WiltedMacFeedsView(model: fixture.model, policyBoard: board),
                size: CGSize(width: 1_000, height: 2_000)
            )
            XCTAssertFalse(shown.contains { $0.contains("Waiting for space") }, "\(shown)")
            XCTAssertFalse(shown.contains { $0.contains("never removes") }, "\(shown)")
        }
    }

    func testRaisingTheLimitFillsOpenPlacesAndLoweringItNeverRemovesAnything() async throws {
        let fixture = try await makeFixture(
            policy: FeedAutomationPolicy(autoKeep: .on, keptLimit: .explicit(1)),
            kept: [Spec(guid: "k", day: 0)],
            undecided: [Spec(guid: "a", day: 1), Spec(guid: "b", day: 2)]
        )
        let board = WiltedMacFeedPolicyBoard(model: fixture.model)
        await board.reload()
        XCTAssertEqual(board.waitingEpisodes(forFeed: fixture.feed).count, 2)

        XCTAssertTrue(board.update(fixture.feed, keptLimit: .explicit(2)))
        await board.settle()
        XCTAssertEqual(
            fixture.model.podcastQueueIDs, [fixture.ids["k"]!, fixture.ids["a"]!],
            "the open place took the oldest waiting episode"
        )
        XCTAssertEqual(board.waitingEpisodes(forFeed: fixture.feed).map(\.id), [fixture.ids["b"]!])

        XCTAssertTrue(board.update(fixture.feed, keptLimit: .explicit(1)))
        await board.settle()
        XCTAssertEqual(
            fixture.model.podcastQueueIDs, [fixture.ids["k"]!, fixture.ids["a"]!],
            "a lower limit never removes an episode already kept"
        )
        XCTAssertEqual(board.waitingEpisodes(forFeed: fixture.feed).map(\.id), [fixture.ids["b"]!])
    }

    func testEveryShowSettingControlKeepsItsAccessibleLabelAndFeedEntry() throws {
        let source = try ["WiltedMacShowSettingsView.swift", "WiltedMacShowSettingsRows.swift"]
            .map { try WiltedMacHeadless.viewSource($0) }.joined(separator: "\n")
        for identifier in [
            "wilted-feed-policy-auto-keep", "wilted-feed-policy-auto-download",
            "wilted-feed-policy-auto-prepare", "wilted-feed-policy-kept-limit-mode",
            "wilted-feed-policy-ad-free", "wilted-feed-policy-remove-self-promotion",
            "wilted-feed-policy-send-for-ad-finding", "wilted-feed-policy-news",
        ] {
            XCTAssertTrue(source.contains(identifier), identifier)
        }
        for label in [
            "Auto keep for \\(subscription.title)", "Auto download for \\(subscription.title)",
            "Auto prepare for \\(subscription.title)", "Kept limit for \\(subscription.title)",
            "Number of episodes kept for \\(subscription.title)",
            "Remove ads for \\(subscription.title)", "Send \\(subscription.title) for ad finding",
        ] {
            XCTAssertTrue(source.contains("\"\(label)\""), label)
        }
        let feeds = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        XCTAssertTrue(feeds.contains("WiltedMacShowSettingsView(model: model, board: policyBoard, subscription: subscription)"))
    }

    // MARK: Global Auto keep and kept limit

    func testGlobalAutoKeepAndKeptLimitRoundTripAndAUseGlobalFeedFollowsThem() async throws {
        let fixture = try await makeFixture(
            kept: [Spec(guid: "k", day: 0)], undecided: [Spec(guid: "a", day: 1), Spec(guid: "b", day: 2)]
        )
        XCTAssertFalse(WiltedAutomationSettings.defaults.autoKeepNewEpisodes)
        XCTAssertNil(WiltedAutomationSettings.defaults.keptLimitPerFeed)
        let board = WiltedMacFeedPolicyBoard(model: fixture.model)
        await board.reload()
        XCTAssertEqual(board.summary(for: fixture.feed).map(\.value), ["Off", "Off", "On", "No limit"])
        XCTAssertTrue(board.waitingEpisodes(forFeed: fixture.feed).isEmpty)

        fixture.model.updateAutomationSettings { $0.settingAutoKeepNewEpisodes(true) }
        fixture.model.updateAutomationSettings { $0.settingKeptLimitPerFeed(1) }
        XCTAssertEqual(board.summary(for: fixture.feed).map(\.value), ["On", "Off", "On", "1 episode"],
                       "Resolved now follows the global values for a Use global feed")
        XCTAssertEqual(board.waitingEpisodes(forFeed: fixture.feed).map(\.id), [fixture.ids["a"]!, fixture.ids["b"]!])
        XCTAssertTrue(board.update(fixture.feed, autoKeep: .off))
        XCTAssertEqual(board.summary(for: fixture.feed).first?.value, "Off", "a feed override still beats the global value")
        XCTAssertTrue(board.update(fixture.feed, autoKeep: .useGlobal, keptLimit: .explicit(7)))
        XCTAssertEqual(board.summary(for: fixture.feed).last?.value, "7 episodes")
        await board.settle()

        await fixture.model.close()
        let relaunched = try await relaunch(fixture)
        XCTAssertTrue(relaunched.automationSettings.autoKeepNewEpisodes)
        XCTAssertEqual(relaunched.automationSettings.keptLimitPerFeed, 1)
        relaunched.updateAutomationSettings { $0.settingKeptLimitPerFeed(nil) }
        XCTAssertNil(relaunched.automationSettings.keptLimitPerFeed, "No limit is storable again")
        XCTAssertEqual(
            relaunched.automationSettings.feedAutomationDefaults,
            EpisodeAdmissionService.globalDefaults(relaunched.automationSettings)
        )
        XCTAssertEqual(
            relaunched.automationSettings.feedAutomationDefaults,
            .init(autoKeep: true, autoDownload: false, autoPrepare: true, keptLimit: nil)
        )
    }

    func testShowSettingsPageAndFeedsRenderAtTheMinimumWindowWidthAndWide() async throws {
        let fixture = try await makeFixture(
            policy: FeedAutomationPolicy(autoKeep: .on, keptLimit: .explicit(1)),
            kept: [Spec(guid: "k", day: 0)], undecided: [Spec(guid: "a", day: 1)]
        )
        let board = WiltedMacFeedPolicyBoard(model: fixture.model)
        await board.reload()
        let subscription = try XCTUnwrap(fixture.model.subscriptions.first)
        let narrowWidth = WiltedMacShellLayout.windowMinimumWidth(scale: fixture.model.textScale)
        XCTAssertGreaterThan(narrowWidth, 0)
        for width in [narrowWidth, 1_400] {
            let feeds = try WiltedMacHeadless.recognizedText(
                WiltedMacFeedsView(model: fixture.model, policyBoard: board), size: CGSize(width: width, height: 2_000)
            ).joined(separator: "\n")
            XCTAssertEqual(feeds.split(separator: "\n").filter { String($0).caseInsensitiveCompare("Waiting for space") == .orderedSame }.count, 1, "\(width): \(feeds)")
            XCTAssertTrue(feeds.contains("never removes"), "\(width): \(feeds)")
        }
        // No per-show playback rows exist yet (speed and start point are WL-I1/WL-19), so the empty
        // Playback section stays hidden; testRenderedSectionsHaveRowsInDefaultOrderForBothFeedKinds pins that.
        let page = WiltedMacShowSettingsView(model: fixture.model, board: board, subscription: subscription)
        let expectations: [(WiltedMacShowSettingsView.Section, [String])] = [
            (.newEpisodes, ["New episodes", "Kept limit", "Default:"]), (.ads, ["Ads"]),
            (.type, ["Type"]), (.details, ["Details"]),
        ]
        for width in [narrowWidth, CGFloat(1_400)] {
            for (section, labels) in expectations {
                let shown = try WiltedMacHeadless.showSectionText(page, section, width: min(800, width - 48))
                    .joined(separator: " ")
                for text in labels {
                    XCTAssertTrue(shown.contains(text), "\(text) in \(shown)")
                }
            }
        }
        fixture.model.settingsSection = .newEpisodes
        let settingsSize = CGSize(width: narrowWidth, height: 1_400)
        let mountedSettings = WiltedMacHeadless.hosted(
            WiltedMacSettingsView(model: fixture.model), size: settingsSize
        )
        defer { withExtendedLifetime(mountedSettings.window) {} }
        let selectedSectionRendered = await WiltedMacHeadless.eventually("the selected Settings section renders") {
            mountedSettings.window.displayIfNeeded()
            mountedSettings.view.layoutSubtreeIfNeeded()
            guard let text = try? WiltedMacHeadless.recognizedText(in: mountedSettings.view) else { return false }
            return fixture.model.settingsSection == .newEpisodes
                && text.contains { $0.contains("Auto keep") }
        }
        let settings = try WiltedMacHeadless.recognizedText(in: mountedSettings.view).joined(separator: "\n")
        XCTAssertTrue(selectedSectionRendered, settings)
        XCTAssertTrue(settings.contains("Feed defaults"), settings)
        XCTAssertTrue(settings.contains("Auto keep"), settings)
    }

    func testSubscriptionCapacityShowsActualKeptLimitAndWaiting() async throws {
        let f = try await makeFixture(policy: .init(autoKeep: .on, keptLimit: .explicit(2)),
                                      kept: [Spec(guid: "k", day: 0)],
                                      undecided: [Spec(guid: "a", day: 1), Spec(guid: "b", day: 2)])
        let board = WiltedMacFeedPolicyBoard(model: f.model); await board.reload()
        XCTAssertEqual(board.keptCount(forFeed: f.feed), 1)
        XCTAssertEqual(board.waitingEpisodes(forFeed: f.feed).count, 1)
        let text = try capture(WiltedMacFeedsView(model: f.model, policyBoard: board), "capacity", width: 576, height: 1800)
        XCTAssertTrue(text.contains("1 of 2 kept"), text)
        XCTAssertTrue(text.contains("1 waiting for space"), text)
    }

    func testGlobalValuesRemainInlineAndExplicitChoicesKeepTheirMeaning() async throws {
        let f = try await makeFixture(); let board = WiltedMacFeedPolicyBoard(model: f.model); await board.reload()
        let subscription = try XCTUnwrap(f.model.subscriptions.first)
        let content = WiltedMacShowSettingsView(model: board.model, board: board, subscription: subscription)
        let inherited = try capture(content, "inherited", width: 900, height: 1_600)
        XCTAssertTrue(inherited.contains("Same as default"), inherited)
        XCTAssertTrue(inherited.contains("Default: Off"), inherited)
        XCTAssertTrue(inherited.contains("Default: On"), inherited)
        XCTAssertTrue(inherited.contains("Default: No limit"), inherited)
        XCTAssertFalse(inherited.contains("Resolved now"), inherited)
        f.model.updateAutomationSettings { $0.settingAutoKeepNewEpisodes(true).settingKeptLimitPerFeed(7) }
        XCTAssertEqual(board.policy(for: f.feed), FeedAutomationPolicy(), "the feed still inherits, not a copied value")
        let changed = try capture(content, "inherited-changed", width: 900, height: 1_600)
        XCTAssertTrue(changed.contains("Default: 7 episodes"), changed)
        XCTAssertTrue(board.resolved(for: f.feed).autoKeep)
        XCTAssertTrue(board.update(f.feed, autoKeep: .on, autoDownload: .on, autoPrepare: .off, keptLimit: .explicit(3)))
        await board.settle()
        let explicit = try capture(content, "explicit", width: 900, height: 1_600)
        XCTAssertEqual(board.resolved(for: f.feed), .init(autoKeep: true, autoDownload: true, autoPrepare: false, keptLimit: 3))
        XCTAssertTrue(explicit.contains("episodes"), explicit)
        XCTAssertTrue(explicit.contains("Remove ads"), explicit)
        XCTAssertTrue(explicit.contains("Level voices"), explicit)
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: "Same as default", in: explicit), 2,
                       "the unchanged Remove ads and Level voices controls both inherit their defaults")
    }

    func testFilledRulesKeepPatternCaptionsAndVisibleEnabledCaption() async throws {
        let f = try await makeFixture(); let board = WiltedMacFeedPolicyBoard(model: f.model); await board.reload()
        let editor = board.rulesEditor(for: f.feed); editor.loadIfNeeded()
        let id = editor.addRule(); editor.update(id) { $0.include = "Episode"; $0.exclude = "Bonus" }
        let view = WiltedMacFeedRulesView(editor: editor, subscription: try XCTUnwrap(f.model.subscriptions.first), resolved: board.resolved(for: f.feed))
        let text = try WiltedMacRulesSheetCapture.text(view, size: CGSize(width: WiltedMacFeedRulesView.width, height: WiltedMacFeedRulesView.height), name: "rules-filled", in: self)
        for label in ["Matches", "Unless it also matches", "Rule 1", "On", "Episode", "Bonus"] {
            XCTAssertTrue(text.contains(label), "\(label): \(text)")
        }
        XCTAssertEqual(editor.drafts.first?.include, "Episode"); XCTAssertEqual(editor.drafts.first?.exclude, "Bonus"); await editor.task?.value
    }

    func testNoMatchPreviewStatesTheActualAutoKeepConsequence() async throws {
        let f = try await makeFixture(policy: .init(autoKeep: .on), undecided: [Spec(guid: "a", day: 0)])
        let board = WiltedMacFeedPolicyBoard(model: f.model); await board.reload()
        let editor = board.rulesEditor(for: f.feed); editor.loadIfNeeded()
        let id = editor.addRule(); editor.update(id) { $0.include = "Never matches" }
        editor.preview(); await editor.task?.value
        let row = try XCTUnwrap(editor.plan?.rows.first)
        XCTAssertEqual(row.result, .noMatch); XCTAssertEqual(row.outcome, .keep)
        let view = WiltedMacFeedRulesView(editor: editor, subscription: try XCTUnwrap(f.model.subscriptions.first), resolved: board.resolved(for: f.feed))
        let text = try WiltedMacRulesSheetCapture.text(view, size: CGSize(width: WiltedMacFeedRulesView.width, height: WiltedMacFeedRulesView.height), name: "rules-preview", in: self)
        XCTAssertTrue(text.contains("Rule results"), text)
        XCTAssertTrue(text.contains("Kept by Auto keep"), text)
        await editor.task?.value; XCTAssertEqual(f.model.podcastQueueIDs, [], "preview does not apply the proposed Keep")
    }

    func testShowSettingsAndTheRulesSheetOpenAtTheirMinimumSizes() async throws {
        let f = try await makeFixture(); let board = WiltedMacFeedPolicyBoard(model: f.model); await board.reload()
        let subscription = try XCTUnwrap(f.model.subscriptions.first)
        let page = WiltedMacShowSettingsView(model: f.model, board: board, subscription: subscription)
        XCTAssertGreaterThanOrEqual(NSHostingView(rootView: page).fittingSize.width, 720)
        let rules = WiltedMacFeedRulesView(editor: board.rulesEditor(for: f.feed), subscription: subscription, resolved: board.resolved(for: f.feed))
        let opening = NSHostingView(rootView: rules).fittingSize
        XCTAssertGreaterThanOrEqual(opening.width, 720); XCTAssertGreaterThanOrEqual(opening.height, 560)
        let text = try WiltedMacRulesSheetCapture.text(rules, size: CGSize(width: 720, height: 560), name: "rules-controls", in: self)
        XCTAssertTrue(text.contains("Match rules for Policy Feed"), text); XCTAssertTrue(text.contains("Done"), text)
        XCTAssertFalse(text.contains("Show settings"), "the rules sheet has no page-back control: \(text)"); await board.rulesEditor(for: f.feed).task?.value
    }

    func testNewEpisodesSettingsDoesNotRepeatDownloadAndPrepareDefaults() async throws {
        let f = try await makeFixture(); let board = WiltedMacFeedPolicyBoard(model: f.model); await board.reload()
        f.model.settingsSection = .newEpisodes
        for scale: WiltedTheme.TextScale in [.standard, .large] {
            f.model.setTextScale(scale)
            let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            for width: CGFloat in [minimum, 1400] {
                let detail = width - WiltedMacShellLayout.sidebarIdealWidth
                let text = try capture(
                    WiltedMacSettingsView(model: f.model).automationCard.environment(\.wiltedTextScale, scale),
                    "defaults-\(scale.rawValue)-\(Int(width))", width: detail, height: 900
                )
                for label in ["Download everything in Larder", "Prepare everything downloaded", "Auto keep", "Kept limit"] {
                    XCTAssertTrue(text.contains(label), text)
                }
                XCTAssertFalse(text.contains("Set in Larder"), text)
                XCTAssertFalse(text.contains("Set in Preparing"), text)
            }
        }
        let source = try WiltedMacHeadless.viewSource("WiltedMacShowSettingsView.swift")
        XCTAssertTrue(source.contains("wilted-show-settings-page-\\(feedID)"))
        XCTAssertTrue(source.contains("accessibilityIdentifier(\"wilted-show-settings-rename\")"))
    }

    // MARK: Send this show for ad finding

    private func makeFixture(
        policy: FeedAutomationPolicy = FeedAutomationPolicy(), kept: [Spec] = [], undecided: [Spec] = []
    ) async throws -> Fixture {
        let directory = wiltedTemporaryDirectory("feed-policy")
        let feedURL = self.feedURL
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let subscribedAt = Timestamp(Date(timeIntervalSince1970: 1_672_531_200))
        let preferences = WiltedMacTestPreferences.ephemeral()
        let specs = kept + undecided
        let keptIDs = try kept.map { try itemID($0) }
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            storeBootstrap: { url in
                let store = try LocalLibraryStore(url: url)
                try await store.save(feed: try PodcastFeed(
                    itemID: feedID, canonicalURL: feedURL, title: "Policy Feed", createdAt: subscribedAt
                ))
                try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: subscribedAt))
                for spec in specs {
                    try await store.save(episode: try PodcastEpisode(
                        itemID: try ItemID.derivePodcastEpisode(
                            feedURL: feedURL, rssGUID: spec.guid, enclosureURL: spec.enclosureURL
                        ),
                        feedID: feedID, feedURL: feedURL, rssGUID: spec.guid, title: spec.title,
                        publishedTime: Timestamp(spec.published), enclosureURL: spec.enclosureURL,
                        enclosureMediaType: "audio/mpeg", createdAt: subscribedAt
                    ))
                }
                if !keptIDs.isEmpty {
                    try await store.replacePodcastQueue(
                        try PodcastQueueState(episodeIDs: keptIDs, currentEpisodeID: nil)
                    )
                    for id in keptIDs {
                        try await store.save(episodeDecision: .init(
                            episodeID: id, decision: .keep, source: .manual, decidedAt: subscribedAt
                        ))
                    }
                }
                try await store.save(feedAutomationPolicy: policy, for: feedID)
                return store
            },
            preferences: preferences
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        addTeardownBlock { await model.close() }
        let ids = Dictionary(uniqueKeysWithValues: try specs.map { ($0.guid, try itemID($0).rawValue) })
        return Fixture(
            model: model, directory: directory, preferences: preferences, feedID: feedID, ids: ids
        )
    }

    /// A model on the same directory and defaults, the way a relaunch finds them.
    private func relaunch(_ fixture: Fixture) async throws -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: fixture.directory, preferences: fixture.preferences
        )
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        addTeardownBlock { await model.close() }
        return model
    }

    private func itemID(_ spec: Spec) throws -> ItemID {
        try ItemID.derivePodcastEpisode(feedURL: feedURL, rssGUID: spec.guid, enclosureURL: spec.enclosureURL)
    }
}
