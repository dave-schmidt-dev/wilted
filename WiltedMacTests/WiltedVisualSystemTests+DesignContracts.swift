import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// Design-system contracts that sit outside the episode lifecycle: preview coverage, symbols, contrast,
/// native window behaviour, removed-episode metadata, producer copy and duration formatting.
extension WiltedVisualSystemTests {
    func testPreviewMatrixCoversEveryRequiredState() {
        XCTAssertEqual(WiltedPreviewFixture.matrix.count, WiltedPreviewState.allCases.count)
        XCTAssertEqual(Set(WiltedPreviewFixture.matrix.map(\.id)).count, WiltedPreviewFixture.matrix.count)
        XCTAssertEqual(WiltedVisualVariant.matrix.count, 8)
        XCTAssertTrue(WiltedPreviewState.allCases.contains(.cancelling))
        XCTAssertTrue(WiltedPreviewState.allCases.contains(.iCloudUnavailable))
        XCTAssertTrue(WiltedPreviewState.allCases.contains(.incompatibleRevision))
    }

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

    func testLightAndDarkLeafPassReadableContrast() {
        XCTAssertEqual(WiltedTheme.lightHex[.wiltedLeaf], 0x4D6B22)
        for scheme in [ColorScheme.light, .dark] {
            let page = WiltedTheme.hex(for: .page, scheme: scheme)
            let card = WiltedTheme.hex(for: .card, scheme: scheme)
            let leaf = WiltedTheme.hex(for: .wiltedLeaf, scheme: scheme)
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(leaf, page), 4.5)
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(leaf, card), 4.5)
        }
    }

    func testPrimaryAndSecondaryTextPassReadableContrast() {
        for scheme in [ColorScheme.light, .dark] {
            let page = WiltedTheme.hex(for: .page, scheme: scheme)
            let primary = WiltedTheme.hex(for: .primaryText, scheme: scheme)
            let secondary = WiltedTheme.hex(for: .secondaryText, scheme: scheme)
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(primary, page), 4.5)
            XCTAssertGreaterThanOrEqual(WiltedTheme.contrastRatio(secondary, page), 4.5)
        }
    }

    /// The producer surfaces put body and status text on `.card`, not just on
    /// `.page`. That pairing shipped untested until the Mac producer screens
    /// adopted the token set, so it is asserted here rather than assumed.
    func testCardTextPairingsPassReadableContrast() {
        for scheme in [ColorScheme.light, .dark] {
            let card = WiltedTheme.hex(for: .card, scheme: scheme)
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
        XCTAssertEqual(WiltedMacNavigation.allCases.map(\.title), ["Larder", "Feeds", "Settings"])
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

    /// Removed rows carry enough presentation metadata to name the episode,
    /// its feed, and its retained Prep history without reconstructing a deleted
    /// episode record.
    func testRemovedEpisodePresentationMetadataNamesPrepHistory() {
        let removed = WiltedMacDismissedEpisode(
            id: "episode-id", feedID: "feed-id", title: "Recovered episode",
            feedTitle: "Field Notes", dismissedAt: Date(timeIntervalSince1970: 1_700_000_000),
            hasPreparationHistory: true
        )
        XCTAssertEqual(removed.title, "Recovered episode")
        XCTAssertEqual(removed.feedTitle, "Field Notes")
        XCTAssertTrue(removed.hasPreparationHistory)
        XCTAssertEqual(removed.id, "episode-id", "Restore identity must remain stable across renders")
    }

    // The removed-episodes card and its rows were deleted with the Larder in
    // Phase 0b; the accessibility-containment assertion that lived here is
    // waiting on Task 2.4 to decide where restore lives. Reinstate it against
    // that surface rather than reconstructing the old one.

    /// The producer window has no Downloads destination, so its copy must not
    /// send the reader to one. This was shipped: the Mac empty player told the
    /// reader to visit Downloads, and no pixel baseline could catch it because
    /// the Mac baselines always render the player, never the empty state.
    func testProducerCopyNamesOnlyProducerDestinations() {
        let producerDestinations = WiltedMacNavigation.allCases
        XCTAssertEqual(producerDestinations.map(\.title), ["Larder", "Feeds", "Settings"])

        XCTAssertFalse(
            WiltedScreenCopy.nowPlayingEmptyDetailProducer.contains(WiltedScreenCopy.downloads),
            "Producer copy must not point at a destination the Mac window does not have."
        )
        XCTAssertTrue(
            WiltedScreenCopy.nowPlayingEmptyDetailProducer.contains(WiltedScreenCopy.library)
        )
        // The listener does have Downloads, so its wording legitimately differs.
        XCTAssertTrue(WiltedScreenCopy.nowPlayingEmptyDetailListener.contains(WiltedScreenCopy.library))
        XCTAssertFalse(WiltedScreenCopy.nowPlayingEmptyDetailListener.contains(WiltedScreenCopy.downloads))
        XCTAssertFalse(
            WiltedScreenCopy.libraryEmptyDetailProducer.contains(WiltedScreenCopy.downloads)
        )
    }

    /// Emphasis without letting colour carry state alone: every phase still
    /// renders its own name, and only the phases that mean something distinct
    /// get a non-neutral tone.
    func testSyncPhasesCarryTheirOwnToneAndText() {
        let expected: [(WiltedMacSyncPhase, WiltedStatusTone)] = [
            (.disabled, .neutral), (.idle, .neutral), (.cancelled, .neutral),
            (.staging, .active), (.fetching, .active), (.sending, .active),
            (.completed, .positive), (.quarantined, .caution), (.failed, .failure)
        ]
        for (phase, tone) in expected {
            XCTAssertEqual(phase.tone, tone, "wrong tone for \(phase.rawValue)")
            XCTAssertFalse(phase.rawValue.isEmpty)
        }
        XCTAssertEqual(WiltedMacSyncPhase.quarantined.rawValue.capitalized, "Quarantined")
    }

    func testDeterministicRenderArtifactDoesNotDrift() {
        let variant = WiltedVisualVariant(
            appearance: .light,
            dynamicType: .xxxLarge,
            reduceMotion: true
        )
        XCTAssertEqual(
            WiltedPreviewState.emptyLibrary.renderSignature(variant: variant),
            "2ba6962858bc3fb7"
        )
        let signatures = Set(
            WiltedPreviewState.allCases.flatMap { state in
                WiltedVisualVariant.matrix.map { state.renderSignature(variant: $0) }
            }
        )
        XCTAssertEqual(signatures.count, WiltedPreviewState.allCases.count * WiltedVisualVariant.matrix.count)
    }

    /// The reported defect: a 29-minute article read "1743 seconds" on both
    /// platforms. These lock the format, not just the fix.
    func testDurationsReadAsClockTimeRatherThanRawSeconds() {
        XCTAssertEqual(WiltedDuration.clock(1743), "29:03")
        XCTAssertEqual(WiltedDuration.clock(120), "2:00")
        XCTAssertEqual(WiltedDuration.clock(0), "0:00")
        XCTAssertEqual(WiltedDuration.clock(9), "0:09")
        XCTAssertEqual(WiltedDuration.clock(3600), "1:00:00")
        XCTAssertEqual(WiltedDuration.clock(3661), "1:01:01")
        // Nothing may print a negative or non-finite clock.
        XCTAssertEqual(WiltedDuration.clock(-90), "0:00")
        XCTAssertEqual(WiltedDuration.clock(.infinity), "0:00")
        XCTAssertEqual(WiltedDuration.clock(.nan), "0:00")
        XCTAssertEqual(WiltedDuration.progress(position: 31, duration: 1743), "0:31 of 29:03")
    }

    /// VoiceOver cannot infer units from a colon, so the spoken form must carry
    /// the words. Reading "twenty-nine oh three" is the same defect as printing
    /// "1743".
    func testSpokenDurationsCarryUnitsRatherThanColons() {
        for value in [WiltedDuration.spoken(1743), WiltedDuration.spokenProgress(position: 31, duration: 1743)] {
            XCTAssertFalse(value.contains(":"), "spoken duration must not rely on a colon: \(value)")
            XCTAssertTrue(value.lowercased().contains("minute"), "spoken duration must name its units: \(value)")
        }
    }
}
