import AppKit
import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

/// The Mac redesign's pure logic: when the Larder gets two panes, what a row
/// says about progress, which transcript line a tap or the clock selects, and
/// that the app accent is Wilted's leaf rather than the system blue.
@MainActor
final class WiltedMacRedesignTests: XCTestCase {
    func testLarderHeaderTotalsFollowActualSidebarModeWithoutHidingSectionCounts() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"])
        model.selectedNavigation = .larder
        model.podcastQueueIDs = model.episodes.map(\.id)
        let wide = WiltedMacShellLayout.fullSidebarMinimumWidth(scale: model.textScale) + 100
        let rail = WiltedMacShellLayout.sidePaneMinimumWidth(scale: model.textScale) + 1
        for (name, width, visible, summaryExpected) in [
            ("full", wide, true, false), ("rail", rail, true, true), ("collapsed", wide, false, true)
        ] {
            model.isSidebarVisible = visible
            let view = WiltedMacRootView(model: model)
            let size = CGSize(width: width, height: 1_400)
            let text = try WiltedMacHeadless.recognizedText(view, size: size).joined(separator: " ")
            XCTAssertEqual(text.contains("Audio in Larder:"), summaryExpected, "\(name): \(text)")
            XCTAssertFalse(text.contains("Ready:"), "\(name): the lifecycle filter already owns this count: \(text)")
            XCTAssertTrue(text.contains("Ready"), "section/standing total remains: \(text)")
            if name == "full" {
                XCTAssertTrue(text.localizedCaseInsensitiveContains("Needs Prep"), text)
                XCTAssertTrue(text.localizedCaseInsensitiveContains("In Larder"), text)
            }
            XCTAssertFalse(text.contains("Playback follows Ready episodes"), text)
            XCTAssertFalse(text.contains("downloaded and prepared, playable right now"), text)
            try retainCopyEvidence(WiltedMacHeadless.render(view, size: size), name: "larder-\(name)-light")
        }
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let section = try XCTUnwrap(model.larderSections().first { $0.detail != nil })
        let detail = try XCTUnwrap(section.detail)
        let help = larder.sectionHelp(section, detail: detail)
        let helpText = try WiltedMacHeadless.recognizedText(help, size: CGSize(width: 400, height: 240)).joined(separator: " ")
        XCTAssertTrue(helpText.contains(section.title), helpText)
        try retainCopyEvidence(WiltedMacHeadless.render(help, size: CGSize(width: 400, height: 240)), name: "larder-section-help-light")
    }

    private func retainCopyEvidence(_ bitmap: NSBitmapImageRep, name: String) throws {
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    // MARK: Pane split

    func testPaneStaysInItsBandAndTheListTakesTheRest() {
        var previousList: CGFloat = 0
        let from = WiltedMacLarderLayout.listMinimumWidth + WiltedMacLarderLayout.paneWidth.lowerBound + 1
        for width in stride(from: from, through: 3_000, by: 50) {
            let pane = WiltedMacLarderLayout.paneColumnWidth(detailWidth: width)
            let list = WiltedMacLarderLayout.listColumnWidth(detailWidth: width)
            XCTAssertGreaterThanOrEqual(pane, 420)
            XCTAssertLessThanOrEqual(pane, 480)
            XCTAssertEqual(pane + list + 1, width, accuracy: 0.001, "no width is lost between the two")
            XCTAssertGreaterThanOrEqual(list, WiltedMacLarderLayout.listMinimumWidth)
            XCTAssertGreaterThanOrEqual(list, previousList, "extra width never shrinks the list")
            previousList = list
        }
        XCTAssertEqual(WiltedMacLarderLayout.paneColumnWidth(detailWidth: 3_000), 480,
                       "a very wide window does not widen the pane past its cap")
    }

    // MARK: Rail and bottom bar follow the window width

    func testNarrowingGivesUpTheSidebarBeforeThePane() {
        let full = WiltedMacShellLayout.fullSidebarMinimumWidth()
        let side = WiltedMacShellLayout.sidePaneMinimumWidth()
        XCTAssertEqual(full, 168 + 480 + 420 + 1 + 40, "sidebar + list + pane + divider + slack")
        XCTAssertEqual(side, 56 + 480 + 420 + 1 + 40, "rail + list + pane + divider + slack")
        XCTAssertLessThan(side, full, "the rail comes before the bottom bar")
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: full),
                       WiltedMacShellLayout(sidebar: .full, pane: .side))
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: full - 1),
                       WiltedMacShellLayout(sidebar: .rail, pane: .side))
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: side),
                       WiltedMacShellLayout(sidebar: .rail, pane: .side))
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: side - 1),
                       WiltedMacShellLayout(sidebar: .rail, pane: .bottom))
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: 0),
                       WiltedMacShellLayout(sidebar: .rail, pane: .bottom),
                       "nothing disappears at any width")
    }

    func testWideningReversesBothInOrder() {
        var seen: [WiltedMacShellLayout] = []
        for width in stride(from: CGFloat(500), through: 2_000, by: 10) {
            let layout = WiltedMacShellLayout.resolve(windowWidth: width)
            if seen.last != layout { seen.append(layout) }
        }
        XCTAssertEqual(seen, [
            WiltedMacShellLayout(sidebar: .rail, pane: .bottom),
            WiltedMacShellLayout(sidebar: .rail, pane: .side),
            WiltedMacShellLayout(sidebar: .full, pane: .side),
        ])
    }

    /// At every text size and width the list keeps its minimum, and the pane
    /// is beside it only when both fit: the rail never costs the list room.
    func testTheListAlwaysKeepsItsMinimumAtEveryTextSize() {
        for scale in WiltedTheme.TextScale.allCases {
            let listMinimum = WiltedTheme.scaled(WiltedMacLarderLayout.listMinimumWidth, scale: scale)
            let windowMinimum = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            XCTAssertGreaterThanOrEqual(windowMinimum, WiltedMacShellLayout.railWidth + listMinimum)
            var rankOfPrevious = 0
            for width in stride(from: windowMinimum, through: 3_000, by: 5) {
                let layout = WiltedMacShellLayout.resolve(windowWidth: width, scale: scale)
                let sidebarWidth = layout.sidebar == .rail
                    ? WiltedMacShellLayout.railWidth
                    : WiltedTheme.scaled(WiltedMacShellLayout.sidebarIdealWidth, scale: scale)
                let pane = layout.pane == .side ? WiltedMacLarderLayout.paneWidth.lowerBound + 1 : 0
                XCTAssertGreaterThanOrEqual(width - sidebarWidth - pane, listMinimum,
                                            "\(scale) \(width)")
                let rank = (layout.sidebar == .full ? 1 : 0) + (layout.pane == .side ? 1 : 0)
                XCTAssertGreaterThanOrEqual(rank, rankOfPrevious, "widening never takes an area away")
                rankOfPrevious = rank
            }
        }
    }

    func testEnlargedTextRaisesBothThresholds() {
        XCTAssertGreaterThan(WiltedMacShellLayout.fullSidebarMinimumWidth(scale: .largest),
                             WiltedMacShellLayout.fullSidebarMinimumWidth(scale: .standard))
        XCTAssertGreaterThan(WiltedMacShellLayout.sidePaneMinimumWidth(scale: .largest),
                             WiltedMacShellLayout.sidePaneMinimumWidth(scale: .standard))
        XCTAssertGreaterThan(WiltedMacShellLayout.windowMinimumWidth(scale: .largest),
                             WiltedMacShellLayout.windowMinimumWidth(scale: .standard))
    }

    /// Neither side area has a way to be hidden: the sidebar is a column of
    /// the root rather than a split-view column (which cannot change width at
    /// run time, nor be kept from hiding). The toggle collapses labels only.
    func testNothingCanHideTheRailOrThePane() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("WiltedMac/Views")
        let root = try String(contentsOf: views.appendingPathComponent("WiltedMacRootView.swift"), encoding: .utf8)
        let larder = try String(contentsOf: views.appendingPathComponent("WiltedMacLarderView.swift"), encoding: .utf8)
        XCTAssertFalse(root.contains("NavigationSplitView("))
        XCTAssertTrue(root.contains(".frame(width: sidebarColumnWidth)"))
        XCTAssertFalse(root.contains("shell.sidebar != .hidden"), "collapse never removes navigation")
        XCTAssertTrue(root.contains(".frame(minWidth: WiltedMacShellLayout.windowMinimumWidth("))
        // Reported 2026-12-21: with no minimum height the window shrank to the headline ticker alone.
        XCTAssertTrue(root.contains("minHeight: WiltedMacShellLayout.windowMinimumHeight)"))
        XCTAssertGreaterThanOrEqual(WiltedMacShellLayout.windowMinimumHeight, 480)
        XCTAssertFalse(larder.contains("Hide Now Playing"))
        XCTAssertTrue(larder.contains("paneMode: WiltedMacPaneMode"))
    }

    func testFixtureWindowWidthIsReadOnlyFromAFixtureLaunch() {
        let fixture = ["app", "--wilted-ui-fixture-larder-demo", WiltedMacFixtureWindowWidth.argument, "900"]
        XCTAssertEqual(WiltedMacFixtureWindowWidth.width(arguments: fixture), 900)
        XCTAssertNil(WiltedMacFixtureWindowWidth.width(arguments: ["app", WiltedMacFixtureWindowWidth.argument, "900"]),
                     "a normal launch never reads it")
        XCTAssertNil(WiltedMacFixtureWindowWidth.width(
            arguments: ["app", "--wilted-ui-fixture-larder-demo", WiltedMacFixtureWindowWidth.argument, "-3"]))
        XCTAssertNil(WiltedMacFixtureWindowWidth.width(
            arguments: ["app", "--wilted-ui-fixture-larder-demo", WiltedMacFixtureWindowWidth.argument]))
    }

    func testFixtureSizingPreservesUsableHeightThroughZeroInitialSceneLayout() {
        for width in [CGFloat(900), 1200, 1400] {
            for height in [CGFloat(-16), 0, 12, 398, 450] {
                let size = WiltedMacFixtureWindowWidth.contentSize(
                    current: CGSize(width: 1400, height: height), requestedWidth: width, minimumHeight: 0)
                XCTAssertEqual(size, CGSize(width: width, height: 640),
                               "initial scene height \(height) must not create an invisible fixture window")
            }
            XCTAssertEqual(WiltedMacFixtureWindowWidth.contentSize(
                current: CGSize(width: 900, height: 844), requestedWidth: width, minimumHeight: 0),
                CGSize(width: width, height: 844), "a taller existing viewport is retained")
            XCTAssertEqual(WiltedMacFixtureWindowWidth.contentSize(
                current: .zero, requestedWidth: width, minimumHeight: 720),
                CGSize(width: width, height: 720), "the native content minimum still applies")
        }
    }

    /// Frames already visible stay as they are; a recorded overflow, an oversize frame and offset visible
    /// areas are moved or shrunk inside. Every case also stays fully inside its visible area.
    func testFixtureFrameFitKeepsVisibleFramesAndMovesOrShrinksOthersInside() {
        let primary = CGRect(x: 0, y: 0, width: 1728, height: 1084)
        let offset = CGRect(x: 100, y: 50, width: 1728, height: 1084)
        let cases: [(label: String, proposed: CGRect, visible: CGRect, expected: CGRect)] = [
            ("recorded wide window overflowed the primary screen by 86 pixels",
             CGRect(x: 414, y: 200, width: 1400, height: 640), primary,
             CGRect(x: 328, y: 200, width: 1400, height: 640)),
            ("visible 900 wide frame is kept", CGRect(x: 414, y: 60, width: 900, height: 844), primary,
             CGRect(x: 414, y: 60, width: 900, height: 844)),
            ("visible 1200 wide frame is kept", CGRect(x: 414, y: 60, width: 1200, height: 844), primary,
             CGRect(x: 414, y: 60, width: 1200, height: 844)),
            ("oversize frame shrinks to a visible area left of the origin",
             CGRect(x: -1600, y: -450, width: 2000, height: 1400),
             CGRect(x: -1440, y: -300, width: 1440, height: 1000),
             CGRect(x: -1440, y: -300, width: 1440, height: 1000)),
            ("frame past the right edge moves in", CGRect(x: 1430, y: 900, width: 400, height: 200), offset,
             CGRect(x: 1428, y: 900, width: 400, height: 200)),
            ("frame before the left and bottom edges moves in", CGRect(x: -5, y: -20, width: 900, height: 640), offset,
             CGRect(x: 100, y: 50, width: 900, height: 640)),
        ]
        for test in cases {
            let fitted = WiltedMacFixtureWindowWidth.fittedFrame(test.proposed, inside: test.visible)
            XCTAssertEqual(fitted, test.expected, test.label)
            XCTAssertTrue(test.visible.contains(fitted), "\(test.label): the whole fixture remains visible")
        }
    }

    // MARK: Watermark

    func testPhoneWatermarkKeepsItsSize() {
        XCTAssertEqual(LibraryWatermark.phoneSize, 380)
        XCTAssertEqual(LibraryWatermark.phoneOffset, CGSize(width: 80, height: 90))
    }

    func testWindowedWatermarkIsTwiceTheSizeAndNeverClipped() {
        XCTAssertEqual(LibraryWatermark.windowedSize, 2 * LibraryWatermark.phoneSize)
        let roomy = LibraryWatermark.fittedSize(in: CGSize(width: 1_400, height: 1_400))
        XCTAssertEqual(roomy, LibraryWatermark.windowedSize, "a large area gets the full size")
        for area in [CGSize(width: 900, height: 700), CGSize(width: 600, height: 500),
                     CGSize(width: 480, height: 300), CGSize(width: 200, height: 120)] {
            let side = LibraryWatermark.fittedSize(in: area)
            let extent = side * LibraryWatermark.rotatedExtent
            XCTAssertLessThanOrEqual(extent + LibraryWatermark.fittingInset.trailing, area.width + 0.001)
            XCTAssertLessThanOrEqual(extent + LibraryWatermark.fittingInset.bottom, area.height + 0.001)
        }
        // Kept clear of a head above the rows: the same room, less the head.
        let tall = CGSize(width: 1_400, height: 1_000)
        XCTAssertLessThan(LibraryWatermark.fittedSize(in: tall, topInset: 300),
                          LibraryWatermark.fittedSize(in: tall))
        XCTAssertEqual(LibraryWatermark.fittedSize(in: CGSize(width: 900, height: 600), topInset: 900), 0)
        XCTAssertEqual(LibraryWatermark.fittedSize(in: .zero), 0, "no room draws nothing rather than a negative size")
    }

    // MARK: Pane state survives the layout switch

    func testPaneStateIsReaderOwnedAndOnlyAnEpisodeChangeResetsFollowing() {
        var state = WiltedMacPaneState()
        state.tab = .notes
        state.followsPlayback = false
        // The Larder owns this value, so resolving the layout around it --
        // two-pane, stacked, two-pane again -- never reaches it.
        for width in [1_600, 700, 1_600] as [CGFloat] {
            _ = WiltedMacShellLayout.resolve(windowWidth: width)
        }
        XCTAssertEqual(state.tab, .notes)
        XCTAssertFalse(state.followsPlayback)
        state.episodeChanged()
        XCTAssertTrue(state.followsPlayback, "a new episode starts at its own line")
        XCTAssertEqual(state.tab, .notes, "the reader's tab stays")
    }

    /// Narrow, open Notes in the full-window player, collapse, widen: the pane
    /// opens on Notes. The state's owner takes the collapse, since the pane is
    /// not mounted while the window is narrow.
    func testCollapsingTheFullWindowPlayerCarriesItsSectionToThePane() throws {
        var state = WiltedMacPaneState()
        state.followsPlayback = false
        state.collapsed(to: .notes)
        XCTAssertEqual(state.tab, .notes)
        XCTAssertTrue(state.followsPlayback)
        state.collapsed(to: .transcript)
        XCTAssertEqual(state.tab, .transcript)
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("WiltedMac/Views")
        let root = try String(contentsOf: views.appendingPathComponent("WiltedMacRootView.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("paneState.collapsed(to: section)"))
    }

    /// The state's owner, which outlives the pane, watches the episode; the
    /// pane (unmounted when narrow) must not be the only observer.
    func testEpisodeChangeIsObservedByTheStateOwnerNotThePane() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("WiltedMac/Views")
        let root = try String(contentsOf: views.appendingPathComponent("WiltedMacRootView.swift"), encoding: .utf8)
        let pane = try String(contentsOf: views.appendingPathComponent("WiltedMacNowPlayingPane.swift"), encoding: .utf8)
        XCTAssertTrue(root.contains("paneState.episodeChanged()"))
        XCTAssertFalse(pane.contains("state.episodeChanged()"))
    }

    func testTabChangeResumesFollowing() {
        var state = WiltedMacPaneState()
        state.followsPlayback = false
        state.tab = .notes
        state.tabChanged()
        XCTAssertTrue(state.followsPlayback)
        XCTAssertEqual(state.tab, .notes)
    }

    func testMacSearchHasNoPlaceholderAndRetainsItsAccessibleLabel() throws {
        let source = try ["WiltedMacLarderView.swift", "WiltedMacLarderSearchField.swift"]
            .map { try WiltedMacHeadless.viewSource($0) }.joined()
        XCTAssertTrue(source.contains("WiltedMacLarderSearchField(query: $model.librarySearchQuery) { searchFocusAction = $0 }"))
        XCTAssertTrue(source.contains("context.coordinator.query = $query"))
        XCTAssertTrue(source.contains("setAccessibilityLabel(\"Search episodes\")"))
        XCTAssertTrue(source.contains("field.placeholderString = \"\""))
        XCTAssertTrue(source.contains("window.makeFirstResponder(field)"))
        XCTAssertTrue(source.contains(".focusedSceneValue(\\.wiltedLarderSearchFocus, searchFocusAction)"))
        XCTAssertTrue(source.contains("field.windowChanged = { [weak self] field in self?.windowChanged(field) }"))
        XCTAssertTrue(source.contains("registerFocusAction(nil)"))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let app = try String(contentsOf: root.appendingPathComponent("WiltedMac/WiltedMacApp.swift"), encoding: .utf8)
        XCTAssertNotNil(app.range(of: #"Button\(\"Find…\"\)\s*\{[\s\S]*?focusLarderSearch\?\(\)[\s\S]*?\}"#, options: .regularExpression))
        XCTAssertTrue(app.contains(".keyboardShortcut(\"f\", modifiers: .command)"))
        XCTAssertTrue(app.contains(".disabled(focusLarderSearch == nil)"))

    }

    func testNativeSearchDelegateWritesTheLatestQueryBinding() {
        var original = ""
        var replacement = "new"
        let coordinator = WiltedMacLarderSearchField.Coordinator(
            query: Binding(get: { original }, set: { original = $0 }), registerFocusAction: { _ in })
        let field = WiltedMacLarderSearchField.Field(frame: .zero)
        coordinator.connect(field)
        field.stringValue = "garden"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(original, "garden")
        coordinator.query = Binding(get: { replacement }, set: { replacement = $0 })
        field.stringValue = "quiet"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(replacement, "quiet")
        XCTAssertEqual(original, "garden", "the delegate must not keep the old binding")
        coordinator.disconnect(field)
    }

    func testNativeSearchExternalUpdatePreservesUnchangedEditingSelection() throws {
        var query = "garden"
        let coordinator = WiltedMacLarderSearchField.Coordinator(
            query: Binding(get: { query }, set: { query = $0 }), registerFocusAction: { _ in })
        let field = WiltedMacLarderSearchField.Field(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { coordinator.disconnect(field); window.close() }
        coordinator.connect(field)
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.setSelectedRange(NSRange(location: 1, length: 3))
        coordinator.updateText(field)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 1, length: 3), "unchanged text must retain editor selection")
        query = "external"
        coordinator.updateText(field)
        XCTAssertEqual(field.stringValue, "external", "external model changes reach the native field")
    }

    func testNativeSearchUnmountClearsTheExactFieldCapability() throws {
        var action: (() -> Void)?
        var query = ""
        let coordinator = WiltedMacLarderSearchField.Coordinator(
            query: Binding(get: { query }, set: { query = $0 }), registerFocusAction: { action = $0 })
        let field = WiltedMacLarderSearchField.Field(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { coordinator.disconnect(field); window.close() }
        coordinator.connect(field)
        XCTAssertNil(action, "an unmounted field cannot supply a responder capability")
        window.contentView?.addSubview(field)
        let mountedAction = try XCTUnwrap(action)
        field.removeFromSuperview()
        XCTAssertNil(action, "window detach unregisters the exact field")
        mountedAction()
        WiltedMacLarderSearchField.dismantleNSView(field, coordinator: coordinator)
        XCTAssertNil(action)
        field.stringValue = "orphan"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        XCTAssertEqual(query, "", "dismantled delegates cannot keep writing the model")
    }

    func testLarderHasNoRedundantArticleAddButton() throws {
        let source = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        XCTAssertFalse(source.contains("wilted-larder-add-button"))
    }

    /// The list is one view in both compositions, so its scroll position is
    /// not rebuilt at the threshold. Structural: asserts the Larder no longer
    /// switches between two separate list subtrees.
    func testLarderKeepsOneListViewAcrossTheLayoutSwitch() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WiltedMac/Views/WiltedMacLarderView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(source.components(separatedBy: "WiltedMacDestination(").count - 1, 1,
                       "one list destination, not one per layout")
        XCTAssertFalse(source.contains("switch paneMode"))
        XCTAssertFalse(source.contains("WiltedMacNowPlayingPane("))
        let root = try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent("WiltedMacRootView.swift"), encoding: .utf8)
        XCTAssertEqual(root.components(separatedBy: "WiltedMacNowPlayingPane(model: model, state: $paneState)").count - 1, 1)
        XCTAssertTrue(root.contains("@State private var paneState = WiltedMacPaneState()"))
        XCTAssertTrue(root.contains("playerPresentation == nil && shell.pane == .bottom"))
        XCTAssertFalse(root.contains("model.selectedNavigation != .larder"))
    }

    // MARK: Transcript mapping

    private let transcript = WiltedMacTranscript(
        availability: .available, text: "a b c",
        cues: [
            WiltedMacTranscriptCue(id: 0, startSeconds: 2, endSeconds: 4, text: "a"),
            WiltedMacTranscriptCue(id: 1, startSeconds: 4, endSeconds: 6, text: "b"),
            WiltedMacTranscriptCue(id: 2, startSeconds: 6, endSeconds: 9, text: "c"),
        ],
        timingSource: "synced"
    )

    func testTappedLineSeeksToItsOwnCue() {
        XCTAssertEqual(transcript.cue(forLineID: 1)?.startSeconds, 4)
        XCTAssertEqual(transcript.cue(forLineID: 2)?.text, "c")
    }

    func testStaleLineSeeksNowhere() {
        XCTAssertNil(transcript.cue(forLineID: 3), "a line from a longer, replaced transcript must not trap")
        XCTAssertNil(transcript.cue(forLineID: -1))
    }

    func testCurrentLineFollowsThePlayheadForThePaneToo() {
        XCTAssertNil(transcript.cueIndex(at: 1))
        XCTAssertEqual(transcript.cueIndex(at: 4.5), 1)
        XCTAssertEqual(transcript.cueIndex(at: 100), 2)
    }

    // MARK: Scrubber labels

    func testScrubberLabels() {
        XCTAssertEqual(WiltedMacScrubberLabels.elapsed(65), "1:05")
        XCTAssertEqual(WiltedMacScrubberLabels.remaining(position: 65, duration: 125), "-1:00")
        XCTAssertEqual(WiltedMacScrubberLabels.remaining(position: 500, duration: 125), "-0:00")
    }

    // MARK: Accent

    /// The accent asset must be the theme's leaf in both appearances, so an
    /// unthemed control and the sidebar never fall back to system blue.
    func testAccentColorAssetIsTheThemeLeaf() throws {
        let color = try XCTUnwrap(NSColor(named: "AccentColor", bundle: Bundle(for: WiltedMacModel.self)),
                                  "AccentColor.colorset missing from the app bundle")
        for (name, scheme) in [(NSAppearance.Name.aqua, ColorScheme.light), (.darkAqua, .dark)] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB)
            }
            let rgb = try XCTUnwrap(resolved)
            let hex = WiltedTheme.hex(for: .wiltedLeaf, scheme: scheme)
            XCTAssertEqual(rgb.redComponent, Double((hex >> 16) & 0xFF) / 255, accuracy: 0.003, "\(scheme) red")
            XCTAssertEqual(rgb.greenComponent, Double((hex >> 8) & 0xFF) / 255, accuracy: 0.003, "\(scheme) green")
            XCTAssertEqual(rgb.blueComponent, Double(hex & 0xFF) / 255, accuracy: 0.003, "\(scheme) blue")
        }
    }

    func testSidebarRowsNameLeafForSelectionAndNeverTheSystemAccent() {
        XCTAssertEqual(WiltedMacSidebarStyle.iconToken(isSelected: true), .wiltedLeaf)
        XCTAssertEqual(WiltedMacSidebarStyle.iconToken(isSelected: false), .secondaryText)
        XCTAssertEqual(WiltedMacSidebarStyle.titleToken(isSelected: true), .primaryText)
        XCTAssertEqual(WiltedMacSidebarStyle.titleToken(isSelected: false), .secondaryText)
    }

    /// A playlist's kind once shared the unselected name's colour and differed only in size, so
    /// "Tech" over "Smart" read as one label. Each tag now sits on its own fill, Smart's colour
    /// is not the name's, and the two kinds differ by fill and icon as well as by word.
    func testPlaylistKindTagsStandApartFromTheNameAndEachOther() {
        let smart = WiltedMacSidebarStyle.kindTag(.automatic)
        let manual = WiltedMacSidebarStyle.kindTag(.manual)
        XCTAssertGreaterThan(smart.fillOpacity, 0)
        XCTAssertGreaterThan(manual.fillOpacity, 0)
        XCTAssertNotEqual(smart.fill, manual.fill)
        XCTAssertNotEqual(smart.text, WiltedMacSidebarStyle.titleToken(isSelected: false))
        XCTAssertEqual(PlaylistKind.automatic.displayName, "Smart")
        XCTAssertEqual(PlaylistKind.manual.displayName, "Manual")
        XCTAssertEqual(PlaylistKind.manual.symbol, .basket)
        XCTAssertEqual(PlaylistKind.automatic.symbol, .colander)
    }
    // MARK: Parity with iOS

    /// The sidebar uses iOS's symbols: the Larder is the larder, feeds are the
    /// broccoli, Settings keeps the system gear.
    func testSidebarSymbolsMatchIOS() {
        XCTAssertEqual(WiltedMacNavigation.larder.symbolName, WiltedNavigation.library.symbolName)
        XCTAssertEqual(WiltedMacNavigation.larder.symbolName, WiltedSymbol.larder.rawValue)
        XCTAssertEqual(WiltedMacNavigation.feeds.symbolName, WiltedSymbol.broccoli.rawValue)
        XCTAssertEqual(WiltedMacNavigation.settings.symbolName, WiltedNavigation.settings.symbolName)
    }

    /// Selected B uses a compact 48-point cover to leave height for the reader.
    func testPaneArtworkUsesSelectedBCompact48PointSide() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("WiltedMac/Views/WiltedMacNowPlayingPane.swift"),
            encoding: .utf8)
        XCTAssertTrue(source.contains("WiltedTheme.scaled(48, scale: model.textScale)"))
        XCTAssertFalse(source.contains("WiltedTheme.scaled(110, scale: model.textScale)"))
        XCTAssertFalse(source.contains("size: 220"))
    }
}
