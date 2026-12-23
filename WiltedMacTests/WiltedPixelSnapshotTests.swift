import AppKit
import SwiftUI
import XCTest
@testable import WiltedMac
import WiltedDomain
import WiltedProducer

/// Offscreen snapshot contract for the canonical Mac renderer. The fixed
/// canvas and explicit environment keep these baselines independent of the
/// host window and user accessibility settings.
@MainActor
final class WiltedPixelSnapshotTests: XCTestCase {
    /// Single surfaces and state cards render at card scale.
    let canvas = CGSize(width: 520, height: 260)
    /// Whole-window compositions render at window scale.
    ///
    /// The split-view shells were previously captured on the 520x260 card
    /// canvas, where the sidebar collapses and renders as a blank rectangle —
    /// so the pixel suite never actually saw the navigation it was meant to
    /// verify, and a composition whose sidebar did nothing cleared the gate.
    let windowCanvas = CGSize(width: 1100, height: 700)

    fileprivate static let visualFixtures = WiltedPreviewFixture.matrix
    fileprivate static let visualVariants = WiltedSnapshotContract.renderedVariants

    func testEveryPreviewStateHasLightAndDarkPixelBaselines() {
        for fixture in Self.visualFixtures {
            for variant in Self.visualVariants {
                assertSnapshot(
                    render(WiltedStateCard(fixture: fixture), variant: variant),
                    named: WiltedSnapshotContract.stateName(state: fixture.state, variant: variant),
                    testName: "testEveryPreviewStateHasLightAndDarkPixelBaselines"
                )
            }
        }
    }

    func testPixelSnapshotSelectorsAreUniqueAndComplete() {
        let shellAndStateNames = Self.visualFixtures.flatMap { fixture in
            Self.visualVariants.map { variant in
                WiltedSnapshotContract.stateName(state: fixture.state, variant: variant)
            }
        } + WiltedAppearance.allCases.flatMap { appearance in
            [
                WiltedSnapshotContract.shellName(kind: "library", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "player", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "navigation-selection", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "producer-library", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "producer-url-focus", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "sidebar-full", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "sidebar-rail", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "sidebar-counts", appearance: appearance),
                WiltedSnapshotContract.shellName(kind: "toolbar", appearance: appearance)
            ] + ["add-sheet-link", "add-sheet-results", "add-sheet-followed", "add-sheet-error", "add-sheet-import-progress", "add-sheet-import-refusal",
                "show-settings-article",
                "feeds-article-row", "feeds-row",
                "larder-kind-filter", "larder-real-size-minimum", "larder-real-size-full", "larder-book-row",
                "larder-cloud-keep-stages-wide", "larder-cloud-keep-stages-narrow",
                "larder-cloud-keep-outcomes-wide", "larder-cloud-keep-outcomes-narrow",
                "player-chapters",
                "sidebar-playlists", "playlist-manual", "playlist-rules", "settings-reports",
                "settings-reports-not-ready", "settings-reports-ready",
                "player-bulletin-banner", "larder-report-row", "now-playing-pane"].map {
                WiltedSnapshotContract.shellName(kind: $0, appearance: appearance)
            }
        }
        let settingsNames = [
            "settings-tab-listening-top",
            "settings-tab-listening-scrolled",
            "settings-tab-feeds-reports-top",
            "settings-tab-feeds-reports-scrolled",
            "settings-tab-ads-providers-top",
            "settings-tab-ads-providers-scrolled",
            "settings-tab-library-sync-top",
            "settings-tab-library-sync-scrolled",
            "settings-providers",
            "settings-correction-local",
            "settings-correction-cloud",
        ].map {
            WiltedSnapshotContract.shellName(kind: $0, appearance: .light)
        }
        let deviceNames = [
            "section-devices-synthetic-rows",
            "direct-downloads-device-menu",
            "device-removal-confirmation"
        ].map {
            WiltedSnapshotContract.shellName(kind: $0, appearance: .light)
        }
        let showSettingsNames = ["show-settings", "show-settings-changed"].map {
            WiltedSnapshotContract.shellName(kind: $0, appearance: .light)
        }
        let names = shellAndStateNames + settingsNames + deviceNames + showSettingsNames
        XCTAssertEqual(names.count, WiltedSnapshotContract.expectedPixelBaselineCount)
        XCTAssertEqual(Set(names).count, names.count)
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix("state-") || $0.hasPrefix("mac-shell-") })
    }

    func testLibraryAndPreparingBaselinesContainRenderedControls() throws {
        let lightLibrary = try baselineBitmap(
            testName: "testMacLibraryShellPixelBaselines",
            name: "mac-shell-library-light"
        )
        let darkLibrary = try baselineBitmap(
            testName: "testMacLibraryShellPixelBaselines",
            name: "mac-shell-library-dark"
        )
        XCTAssertGreaterThan(distinctColorCount(in: lightLibrary), 1)
        XCTAssertGreaterThan(distinctColorCount(in: darkLibrary), 1)

        let preparing = try baselineBitmap(
            testName: "testEveryPreviewStateHasLightAndDarkPixelBaselines",
            name: "state-preparing-fetching-light-standard-motion-full"
        )
        XCTAssertGreaterThan(distinctColorCount(in: preparing), 1,
                             "Preparing baseline must contain rendered progress content.")
    }

    /// Window baselines are captured at window scale and their detail region
    /// is genuinely rendered.
    ///
    /// **These baselines do not cover the sidebar, and cannot.** A
    /// `NavigationSplitView`'s navigation column is hosted in a separate
    /// AppKit split-view hierarchy that `NSHostingView.cacheDisplay` does not
    /// draw, so it records as a flat rectangle at any canvas size. That is
    /// precisely why a composition whose sidebar selection did nothing cleared
    /// this suite and was only caught in attended acceptance.
    ///
    /// Sidebar behavior is therefore owned by the Mac XCUITest suite, which
    /// drives the real app: `test01IntakeJourneyAcrossLarderFeedsAndSettings`. This test
    /// asserts only what the pixel path can honestly see, and pins the
    /// detail-region origin so a future change cannot quietly shrink these
    /// back to the card canvas where even the detail region was cropped.
    func testWindowBaselinesCaptureTheDetailRegionAtWindowScale() throws {
        for appearance in ["light", "dark"] {
            let bitmap = try baselineBitmap(
                testName: "testMacPlayerShellPixelBaselines",
                name: "mac-shell-player-\(appearance)"
            )
            XCTAssertEqual(bitmap.pixelsWide, Int(canvas.width))
            XCTAssertEqual(bitmap.pixelsHigh, Int(canvas.height))
        }

        for appearance in ["light", "dark"] {
            for shell in ["producer-library", "navigation-selection"] {
                let testName = shell == "producer-library"
                    ? "testShippingMacProducerPixelBaselines"
                    : "testMacNavigationSelectionPixelBaselines"
                let bitmap = try baselineBitmap(testName: testName, name: "mac-shell-\(shell)-\(appearance)")

                XCTAssertEqual(bitmap.pixelsWide, Int(windowCanvas.width),
                               "\(shell)-\(appearance) must be captured at window scale")
                XCTAssertEqual(bitmap.pixelsHigh, Int(windowCanvas.height),
                               "\(shell)-\(appearance) must be captured at window scale")

                // Sample past the sidebar column into the detail region.
                let detail = NSRect(
                    x: 260, y: 0,
                    width: bitmap.pixelsWide - 260,
                    height: bitmap.pixelsHigh
                )
                XCTAssertGreaterThan(
                    distinctColorCount(in: bitmap, region: detail), 8,
                    "\(shell)-\(appearance) detail region is blank; the destination did not render."
                )
            }
        }
    }

    /// Captures shipping row contents; native List selection chrome is outside this renderer.
    func testMacSidebarFullPixelBaselines() throws {
        try captureSidebar(mode: .full, kind: "sidebar-full", testName: "testMacSidebarFullPixelBaselines")
    }

    func testMacSidebarRailPixelBaselines() throws {
        try captureSidebar(mode: .rail, kind: "sidebar-rail", testName: "testMacSidebarRailPixelBaselines")
    }

    /// The optional figures: two ready beside Larder, one to decide beside Feeds.
    func testMacSidebarCountsPixelBaselines() throws {
        try captureSidebar(mode: .full, kind: "sidebar-counts", testName: "testMacSidebarCountsPixelBaselines",
                           counts: true)
    }

    /// The same controls used by ToolbarItems, without claiming AppKit toolbar chrome.
    func testMacToolbarPixelBaselines() throws {
        for appearance in WiltedAppearance.allCases {
            let model = WiltedMacModel(
                arguments: ["--wilted-ui-fixture-ready"],
                stateDirectoryOverride: wiltedTemporaryDirectory("toolbar-pixel"),
                preferences: WiltedMacTestPreferences.ephemeral())
            let root = WiltedMacRootView(model: model)
            let content = HStack(spacing: WiltedTheme.Spacing.medium) {
                root.wordmarkContent
                root.sidebarToggleContent
            }
            .padding(WiltedTheme.Spacing.medium)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(WiltedTheme.color(.page, scheme: appearance == .dark ? .dark : .light))
            .environment(\.wiltedTextScale, model.textScale)
            let image = render(content,
                variant: .init(appearance: appearance, dynamicType: .standard, reduceMotion: false),
                size: CGSize(width: WiltedMacShellLayout.sidebarIdealWidth + WiltedMacShellLayout.railWidth,
                             height: WiltedMacShellLayout.railWidth))
            let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            XCTAssertGreaterThan(distinctColorCount(in: bitmap), 8, "the wordmark and sidebar control drew")
            assertSnapshot(image, named: WiltedSnapshotContract.shellName(kind: "toolbar", appearance: appearance),
                           testName: "testMacToolbarPixelBaselines")
        }
    }

    private func captureSidebar(
        mode: WiltedMacSidebarMode, kind: String, testName: String, counts: Bool = false
    ) throws {
        for appearance in WiltedAppearance.allCases {
            let model = WiltedMacModel(
                arguments: counts ? [] : ["--wilted-ui-fixture-ready"],
                stateDirectoryOverride: wiltedTemporaryDirectory("sidebar-pixel"),
                preferences: WiltedMacTestPreferences.ephemeral())
            if counts { seedSidebarCountEpisodes(into: model) }
            model.selectedNavigation = .larder
            let sidebar = WiltedMacSidebar(model: model, mode: mode) { model.selectedNavigation = $0 }
            let width = mode == .full
                ? WiltedTheme.scaled(WiltedMacShellLayout.sidebarIdealWidth, scale: model.textScale)
                : WiltedMacShellLayout.railWidth
            let content = VStack(alignment: .leading, spacing: WiltedTheme.Spacing.medium) {
                ForEach(WiltedMacNavigation.allCases) { sidebar.row($0) }
                Spacer(minLength: 0)
            }
            .padding(WiltedTheme.Spacing.small)
            .background(WiltedTheme.color(.page, scheme: appearance == .dark ? .dark : .light))
            .environment(\.wiltedTextScale, model.textScale)
            let image = render(content,
                variant: .init(appearance: appearance, dynamicType: .standard, reduceMotion: false),
                size: CGSize(width: width, height: canvas.height))
            let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            XCTAssertGreaterThan(distinctColorCount(in: bitmap), 8, "shipping navigation contents drew")
            if appearance == .dark {
                XCTAssertGreaterThan(maximumGreen(in: bitmap, region: NSRect(x: 0, y: 0, width: width, height: 28)),
                                     0.65, "selected shipping row resolves dark appearance inside its view body")
            }
            assertSnapshot(image, named: WiltedSnapshotContract.shellName(kind: kind, appearance: appearance),
                           testName: testName)
        }
    }

    private func seedSidebarCountEpisodes(into model: WiltedMacModel) {
        func episode(_ id: String, download: WiltedMacEpisodeDownloadState,
                     preparation: WiltedMacEpisodePreparationState) -> WiltedMacEpisode {
            WiltedMacEpisode(
                id: id, title: id, feedTitle: "Show", summary: "",
                artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
                durationSeconds: 600, playbackSeconds: 0, downloadState: download, preparationState: preparation)
        }
        for id in ["pixel-ready-1", "pixel-ready-2"] {
            let value = episode(id, download: .completed, preparation: .prepared(summary: "Ready"))
            model.installEpisodeForTesting(value)
            model.seedPodcastQueueMembershipForTesting(value)
        }
        model.installEpisodeForTesting(episode("pixel-new", download: .notDownloaded, preparation: .notPrepared))
        model.showsSidebarCounts = true
    }

    func testMacLibraryShellPixelBaselines() {
        for appearance in WiltedAppearance.allCases {
            let variant = WiltedVisualVariant(
                appearance: appearance,
                dynamicType: .standard,
                reduceMotion: false
            )
            assertSnapshot(
                render(WiltedLibraryShell(fixture: WiltedPreviewFixture(state: .emptyLibrary)), variant: variant),
                named: WiltedSnapshotContract.shellName(kind: "library", appearance: appearance),
                testName: "testMacLibraryShellPixelBaselines"
            )
        }
    }

    func testMacPlayerShellPixelBaselines() throws {
        for appearance in WiltedAppearance.allCases {
            let model = WiltedMacModel(arguments: ["--wilted-ui-fixture-ready"], stateDirectoryOverride: wiltedTemporaryDirectory("fixture"), preferences: WiltedMacTestPreferences.ephemeral())
            if let article = model.articles.first { model.openNowPlaying(for: article) }
            let variant = WiltedVisualVariant(
                appearance: appearance,
                dynamicType: .standard,
                reduceMotion: false
            )
            let rendered = render(WiltedMacCompactPlayer(model: model), variant: variant)
            let bitmap = try XCTUnwrap(rendered.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "mac-player-current-\(appearance.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
            assertSnapshot(
                rendered,
                named: WiltedSnapshotContract.shellName(kind: "player", appearance: appearance),
                testName: "testMacPlayerShellPixelBaselines"
            )
        }
    }

    /// The selected pane is rendered as a detail-sized surface, not a taller
    /// version of the old rail. A colour check is deliberate here: there is no
    /// new bitmap baseline until the attended visual review records one.
    func testMacFullWindowPlayerRendersAtDetailHeight() throws {
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: wiltedTemporaryDirectory("fixture"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        if let article = model.articles.first { model.openNowPlaying(for: article) }
        let image = render(
            WiltedMacFullWindowPlayer(
                model: model,
                presentation: .constant(.transcript),
                onSelect: { _ in },
                onCollapse: { _ in }
            ),
            variant: WiltedVisualVariant(appearance: .dark, dynamicType: .standard, reduceMotion: false),
            size: windowCanvas
        )
        let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        XCTAssertEqual(bitmap.pixelsHigh, Int(windowCanvas.height))
        XCTAssertGreaterThan(
            distinctColorCount(
                in: bitmap,
                region: NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
            ),
            8
        )
    }

    func testMacNavigationSelectionPixelBaselines() async {
        for appearance in WiltedAppearance.allCases {
            let model = WiltedMacModel(
                arguments: ["--wilted-ui-fixture-ready"],
                stateDirectoryOverride: wiltedTemporaryDirectory("fixture"),
                preferences: WiltedMacTestPreferences.ephemeral()
            )
            model.selectedNavigation = .settings
            // Settings shows lifetime totals once the background load lands.
            await model.waitForLifetimeStatisticsForTesting()
            let variant = WiltedVisualVariant(
                appearance: appearance,
                dynamicType: .standard,
                reduceMotion: false
            )
            assertSnapshot(
                render(
                    WiltedMacRootView(model: model),
                    variant: variant,
                    size: windowCanvas
                ),
                named: WiltedSnapshotContract.shellName(kind: "navigation-selection", appearance: appearance),
                testName: "testMacNavigationSelectionPixelBaselines"
            )
        }
    }

    func testShippingMacProducerPixelBaselines() {
        for appearance in WiltedAppearance.allCases {
            let model = WiltedMacModel(
                arguments: [
                    "--wilted-ui-fixture-article-flow",
                    "--wilted-ui-fixture-podcasts",
                    "--wilted-ui-fixture-ready",
                    "--wilted-ui-fixture-prepared"
                ], stateDirectoryOverride: wiltedTemporaryDirectory("fixture"), preferences: WiltedMacTestPreferences.ephemeral()
            )
            model.podcastQueueIDs = model.episodes.map(\.id)
            XCTAssertFalse(model.podcastQueueIDs.isEmpty, "the producer capture must show queued podcasts")
            XCTAssertFalse(model.larderVisibleEpisodes.isEmpty, "the Larder capture must contain podcast rows")
            let variant = WiltedVisualVariant(
                appearance: appearance,
                dynamicType: .standard,
                reduceMotion: false
            )
            assertSnapshot(
                render(WiltedMacRootView(model: model), variant: variant, size: windowCanvas),
                named: WiltedSnapshotContract.shellName(kind: "producer-library", appearance: appearance),
                testName: "testShippingMacProducerPixelBaselines"
            )
        }
    }

    func testShippingMacURLFocusPixelBaselines() {
        for appearance in WiltedAppearance.allCases {
            let variant = WiltedVisualVariant(
                appearance: appearance,
                dynamicType: .standard,
                reduceMotion: false
            )
            assertSnapshot(
                render(
                    WiltedMacLinkField(
                        text: .constant("https://example.com/article"),
                        focusedOverride: true
                    ),
                    variant: variant
                ),
                named: WiltedSnapshotContract.shellName(kind: "producer-url-focus", appearance: appearance),
                testName: "testShippingMacURLFocusPixelBaselines"
            )
        }
    }

    /// The Add sheet's reading and book-import states, rendered as the sheet's own content.
    func testMacAddSheetPixelBaselines() async throws {
        let feed = try XCTUnwrap(URL(string: "https://feeds.example.test/followed.xml"))
        let shows = [
            PodcastCatalogShow(collectionID: 1, title: "The Followed Hour", feedURL: feed, author: "Example Audio"),
            PodcastCatalogShow(
                collectionID: 2, title: "Field Notes",
                feedURL: try XCTUnwrap(URL(string: "https://feeds.example.test/field-notes.xml")),
                author: "Example Studio"),
            PodcastCatalogShow(
                collectionID: 3, title: "Slow Radio",
                feedURL: try XCTUnwrap(URL(string: "https://feeds.example.test/slow.xml")), author: nil),
        ]
        let page = try XCTUnwrap(URL(string: "https://blog.example.test/posts/one"))
        let advertised = try XCTUnwrap(URL(string: "https://blog.example.test/feed.xml"))
        let cases: [(kind: String, text: String, followed: Bool, intake: String?,
                     search: WiltedMacAddSession.Search, classify: WiltedMacAddSession.Classify,
                     importState: WiltedMacAddSession.ImportState?)] = [
            ("add-sheet-link", page.absoluteString, false, nil, { _ in [] }, { _ in .articleAdvertisingFeed(advertised) }, nil),
            ("add-sheet-results", "slow", false, nil, { _ in shows }, { _ in .article }, nil),
            ("add-sheet-followed", "hour", true, nil, { _ in shows }, { _ in .article }, nil),
            ("add-sheet-error", feed.absoluteString, false, WiltedMacModel.PodcastFeedHasNoAudio.message,
             { _ in [] }, { _ in .podcastFeed }, nil),
            ("add-sheet-import-progress", "", false, nil, { _ in [] }, { _ in .article },
             .working(fraction: 0.4, detail: "Converting chapter 2 of 5: The Whale")),
            ("add-sheet-import-refusal", "", false, nil, { _ in [] }, { _ in .article },
             .refused("Moby Dick.epub is copy-protected and cannot be imported.")),
        ]
        for testCase in cases {
            for appearance in WiltedAppearance.allCases {
                let model = WiltedMacModel(
                    arguments: ["--wilted-ui-fixture-ready"],
                    stateDirectoryOverride: wiltedTemporaryDirectory(testCase.kind),
                    preferences: WiltedMacTestPreferences.ephemeral())
                if testCase.followed {
                    model.subscriptions = [WiltedMacSubscription(
                        id: try ItemID.derivePodcastFeed(from: feed).rawValue, title: "The Followed Hour",
                        feedURL: feed, episodeCount: 5, subscribedAt: Date(timeIntervalSince1970: 1_700_000_000),
                        enabled: true)]
                }
                let session = model.makeAddSession(
                    search: testCase.search, classify: testCase.classify, linkDebounce: .zero, searchDebounce: .zero)
                session.text = testCase.text
                await session.settle()
                model.podcastFeedDraftStatus = testCase.intake
                if let state = testCase.importState { session.showImportForPreview(state) }
                let content = WiltedMacAddSheetContent(session: session)
                    .environment(\.wiltedTextScale, model.textScale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(WiltedTheme.color(.card, scheme: appearance == .dark ? .dark : .light))
                let image = render(
                    content, variant: .init(appearance: appearance, dynamicType: .standard, reduceMotion: false),
                    size: CGSize(width: 520, height: 420))
                let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                XCTAssertGreaterThan(distinctColorCount(in: bitmap), 8, "\(testCase.kind) drew")
                assertSnapshot(
                    image, named: WiltedSnapshotContract.shellName(kind: testCase.kind, appearance: appearance),
                    testName: "testMacAddSheetPixelBaselines")
            }
        }
    }
}
