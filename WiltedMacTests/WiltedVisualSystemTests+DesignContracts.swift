import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Shared design, system symbols, text contrast and native window behavior.
extension WiltedVisualSystemTests {
    /// The custom symbols are only symbols if the catalog compiled them under
    /// the names the code uses; a typo would draw nothing, silently.
    func testCustomSymbolsResolveFromTheCatalog() {
        for symbol in WiltedSymbol.allCases {
            XCTAssertNotNil(NSImage(named: symbol.rawValue), symbol.rawValue)
        }
        XCTAssertEqual(WiltedMacNavigation.larder.symbolName, WiltedSymbol.larder.rawValue)
        XCTAssertEqual(WiltedMacNavigation.feeds.symbolName, WiltedSymbol.broccoli.rawValue)
        XCTAssertEqual(WiltedPreviewState.preparing(.synthesizing).symbolName, WiltedSymbol.processor.rawValue)
        XCTAssertEqual(WiltedPreviewState.emptyLibrary.symbolName, WiltedSymbol.larder.rawValue)
        XCTAssertFalse(WiltedSymbol.isCustom(WiltedMacNavigation.settings.symbolName))
    }

    func testStatesHaveStableUserFacingMetadata() {
        for state in WiltedPreviewState.allCases {
            XCTAssertFalse(state.id.isEmpty)
            XCTAssertFalse(state.title.isEmpty)
            XCTAssertFalse(state.detail.isEmpty)
            XCTAssertFalse(state.symbolName.isEmpty)
            XCTAssertFalse(state.accessibilityStatus.isEmpty)
        }
    }

    /// One loop over both schemes: the leaf colour against page and card, primary and secondary text against
    /// the page, and every producer-surface token against the card (body and status text sit on `.card`, a
    /// pairing that shipped untested until the Mac producer screens adopted the token set). A failing
    /// pairing names its scheme, token and surface.
    func testLightAndDarkLeafPassReadableContrast() {
        XCTAssertEqual(WiltedTheme.lightHex[.wiltedLeaf], 0x4D6B22)
        for scheme in [ColorScheme.light, .dark] {
            let page = WiltedTheme.hex(for: .page, scheme: scheme)
            let card = WiltedTheme.hex(for: .card, scheme: scheme)
            let leaf = WiltedTheme.hex(for: .wiltedLeaf, scheme: scheme)
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(leaf, page), 4.5, "leaf on page in \(scheme)")
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(leaf, card), 4.5, "leaf on card in \(scheme)")
            for token in [WiltedTheme.ColorToken.primaryText, .secondaryText] {
                let foreground = WiltedTheme.hex(for: token, scheme: scheme)
                XCTAssertGreaterThanOrEqual(
                    WiltedTheme.contrastRatio(foreground, page), 4.5,
                    "\(token) on page fails readable contrast in \(scheme)"
                )
            }
            for token in [WiltedTheme.ColorToken.primaryText, .secondaryText, .success, .error, .progress] {
                let foreground = WiltedTheme.hex(for: token, scheme: scheme)
                XCTAssertGreaterThanOrEqual(
                    WiltedTheme.contrastRatio(foreground, card), 4.5,
                    "\(token) on card fails readable contrast in \(scheme)"
                )
            }
        }
    }

    func testNativeInteractionContract() {
        XCTAssertEqual(WiltedNavigation.allCases.map(\.title), [WiltedScreenCopy.library, WiltedScreenCopy.nowPlaying, WiltedScreenCopy.downloads, WiltedScreenCopy.settings])
        XCTAssertEqual(WiltedMacNavigation.allCases.map(\.title), ["Larder", "Feeds", "Notebook", "Settings"])
        XCTAssertFalse(WiltedMacNavigation.allCases.map(\.rawValue).contains("nowPlaying"))
        XCTAssertEqual(WiltedScreenCopy.libraryEmpty, "Your larder is empty")
        XCTAssertEqual(WiltedScreenCopy.noArticles, "No articles yet")
        XCTAssertEqual(WiltedScreenCopy.addArticle, "Add Article")
        XCTAssertEqual(WiltedScreenCopy.addArticleIdentifier, "wilted-add-article")
        // Larder's box is for articles, and says so: a feed pasted there is
        // handed to Podcast feeds rather than saved as an episode.
        XCTAssertEqual(WiltedScreenCopy.addLink, "Add article")
        XCTAssertEqual(WiltedScreenCopy.addLinkTitle, "Add an article")
        XCTAssertTrue(WiltedScreenCopy.addLinkDetail.contains(WiltedScreenCopy.feeds))
        // Podcast feeds owns subscribing now, so the empty card explains what
        // its own composer accepts instead of sending the reader elsewhere.
        XCTAssertEqual(WiltedScreenCopy.subscribeToPodcast, "Subscribe to a podcast")
        XCTAssertFalse(WiltedScreenCopy.feedsEmptyDetail.contains("above"))
        XCTAssertFalse(WiltedScreenCopy.feedsEmptyDetail.contains(WiltedScreenCopy.library))
        XCTAssertTrue(WiltedScreenCopy.subscribeToPodcastDetail.contains("RSS"))
        XCTAssertEqual(WiltedScreenCopy.stateActionIdentifier, "wilted-state-action")
        XCTAssertEqual(WiltedScreenCopy.libraryIdentifier, "wilted-library")
        XCTAssertEqual(
            WiltedPreviewState.emptyLibrary.accessibilityIdentifier,
            "wilted-state-emptyLibrary"
        )
        XCTAssertEqual(WiltedScreenCopy.downloads, "Downloads")
        XCTAssertEqual(WiltedScreenCopy.noDownloads, "No Downloads")
        XCTAssertEqual(WiltedScreenCopy.downloadsEmptyIdentifier, "wilted-no-downloads")
        XCTAssertEqual(WiltedScreenCopy.nowPlaying, "Now Playing")
        XCTAssertEqual(WiltedScreenCopy.nowPlayingEmptyIdentifier, "wilted-player-empty")
        XCTAssertEqual(WiltedScreenCopy.downloadsIdentifier, "wilted-downloads")
        XCTAssertEqual(WiltedScreenCopy.settings, "Settings")
        XCTAssertEqual(WiltedScreenCopy.settingsIdentifier, "wilted-settings")
        XCTAssertEqual(WiltedPreviewFixture(state: .ready).articleTitle, "Fixture article")
        XCTAssertEqual(WiltedTheme.Spacing.minimumTouchTarget, 44)
        XCTAssertEqual(WiltedMark.geometrySignature, "single-stroke-w:balanced-d6:v2")
        XCTAssertEqual(
            WiltedVisualVariant.matrix.map(\.id),
            [
                "light-standard-motion-full", "light-standard-motion-reduced",
                "light-xxxLarge-motion-full", "light-xxxLarge-motion-reduced",
                "dark-standard-motion-full", "dark-standard-motion-reduced",
                "dark-xxxLarge-motion-full", "dark-xxxLarge-motion-reduced"
            ]
        )
    }

    /// The window keeps its transparent look: the toolbar background and the top
    /// scroll-edge effect are hidden, so no grey band shows across the toolbar on
    /// hover. AppKit chrome cannot be snapshotted headlessly and no snapshot covers
    /// the toolbar, so this source contract pins the modifiers on the window's root.
    func testWindowToolbarBackgroundAndTopScrollEdgeEffectAreHidden() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("WiltedMac/Views/WiltedMacRootView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(".wiltedTransparentToolbar()"), "the split view applies the transparent toolbar")
        XCTAssertTrue(source.contains("toolbarBackgroundVisibility(.hidden, for: .windowToolbar)"))
        XCTAssertTrue(source.contains("scrollEdgeEffectHidden(true, for: .top)"))
        XCTAssertTrue(source.contains("if #available(macOS 26.0, *) {\n            toolbarBackgroundVisibility"), "the scroll-edge effect is macOS 26 API")
    }
}
