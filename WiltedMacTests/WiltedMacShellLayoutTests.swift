import AppKit
import SwiftUI
import Vision
import XCTest
@testable import WiltedMac

/// The toolbar and Work respond independently to width. The player remains above every task.
@MainActor
final class WiltedMacShellLayoutTests: XCTestCase {
    private let destinations: [WiltedMacNavigation] = [.feeds, .larder, .notebook, .settings]
    private let fixture = ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"]

    /// Sample both sides of the Work and toolbar breakpoints.
    private var bands: [(name: String, width: CGFloat, expected: WiltedMacShellLayout)] {
        let side = WiltedMacShellLayout.sidePaneMinimumWidth()
        let full = WiltedMacShellLayout.fullSidebarMinimumWidth()
        return [
            ("narrow", side - 1, WiltedMacShellLayout(sidebar: .rail, pane: .bottom)),
            ("side", side, WiltedMacShellLayout(sidebar: .rail, pane: .side)),
            ("full", full, WiltedMacShellLayout(sidebar: .full, pane: .side)),
        ]
    }

    func testPermanentDestinationsPlaceTheSameInEveryWidthBand() {
        for band in bands {
            for visible in [true, false] {
                let layouts = destinations.map {
                    WiltedMacShellLayout.resolve(for: $0, windowWidth: band.width, sidebarVisible: visible)
                }
                XCTAssertEqual(Set(layouts.map { "\($0)" }).count, 1, "\(band.name) visible=\(visible): \(layouts)")
            }
            XCTAssertEqual(
                WiltedMacShellLayout.resolve(for: .larder, windowWidth: band.width), band.expected, band.name)
        }
        // A shown sidebar is automatic: full or rail, exactly as when nothing is passed.
        for width in stride(from: CGFloat(400), through: 2_000, by: 5) {
            XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: width),
                           WiltedMacShellLayout.resolve(windowWidth: width, sidebarVisible: true),
                           "shown sidebar default equals explicit shown, width=\(width)")
            XCTAssertTrue([WiltedMacSidebarMode.full, .rail].contains(WiltedMacShellLayout.resolve(windowWidth: width).sidebar),
                          "shown sidebar is full or rail, width=\(width)")
        }
    }

    func testCompactToolbarLeavesTheSameWidthForWorkAtEveryDestination() {
        for scale in [WiltedTheme.TextScale.standard, .large] {
            let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            let sideThreshold = WiltedMacShellLayout.sidePaneMinimumWidth(scale: scale)
            let wide = WiltedMacShellLayout.fullSidebarMinimumWidth(scale: scale) + 100
            for destination in destinations {
                for width in [minimum, sideThreshold - 1, sideThreshold, wide] {
                    let collapsed = WiltedMacShellLayout.resolve(
                        for: destination, windowWidth: width, scale: scale, sidebarVisible: false)
                    XCTAssertEqual(collapsed.sidebar, .rail, "\(destination) \(scale) width=\(width): collapse retains navigation")
                    XCTAssertEqual(collapsed.pane, width >= sideThreshold ? .side : .bottom,
                                   "the Work threshold stays independent of toolbar labels")
                }
                let expanded = WiltedMacShellLayout.resolve(
                    for: destination, windowWidth: wide, scale: scale, sidebarVisible: true)
                XCTAssertEqual(expanded.sidebar, .full, "the same preference expands labels when there is room")
            }
            XCTAssertGreaterThanOrEqual(minimum, WiltedTheme.scaled(WiltedMacLarderLayout.listMinimumWidth, scale: scale))
        }
        let side = WiltedMacShellLayout.sidePaneMinimumWidth()
        for width in stride(from: CGFloat(0), through: 2_500, by: 25) {
            XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: width, sidebarVisible: false).sidebar, .rail,
                           "compact keeps the destination picker, width=\(width)")
        }
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: side - 1, sidebarVisible: false),
                       WiltedMacShellLayout(sidebar: .rail, pane: .bottom), "collapsed just below the side threshold")
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: side, sidebarVisible: false),
                       WiltedMacShellLayout(sidebar: .rail, pane: .side), "collapsed at the side threshold")
    }

    func testSidebarToggleRetainsNavigationAndRestoresCollapsedRailBeforeExpanding() async {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let directory = wiltedTemporaryDirectory("sidebar-collapse-persistence")
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: directory, preferences: preferences)
        let width = WiltedMacShellLayout.fullSidebarMinimumWidth() + 100
        model.selectedNavigation = .feeds
        model.selectedPodcastFeedID = "collapse-fixture-feed"
        model.toggleSidebar()
        XCTAssertFalse(model.isSidebarVisible)
        XCTAssertEqual(model.selectedNavigation, .feeds)
        XCTAssertEqual(model.selectedPodcastFeedID, "collapse-fixture-feed")
        XCTAssertEqual(WiltedMacShellLayout.resolve(
            for: model.selectedNavigation, windowWidth: width, sidebarVisible: model.isSidebarVisible).sidebar, .rail)

        let restored = WiltedMacModel(arguments: [], stateDirectoryOverride: directory, preferences: preferences)
        XCTAssertFalse(restored.isSidebarVisible, "the existing saved false preference restores a collapsed rail")
        XCTAssertEqual(restored.selectedNavigation, .feeds)
        XCTAssertEqual(WiltedMacShellLayout.resolve(
            for: restored.selectedNavigation, windowWidth: width, sidebarVisible: restored.isSidebarVisible).sidebar, .rail)
        restored.toggleSidebar()
        XCTAssertTrue(restored.isSidebarVisible)
        XCTAssertEqual(restored.selectedNavigation, .feeds)
        XCTAssertEqual(WiltedMacShellLayout.resolve(
            for: restored.selectedNavigation, windowWidth: width, sidebarVisible: restored.isSidebarVisible).sidebar, .full)
        XCTAssertTrue(preferences.bool(forKey: WiltedMacModel.sidebarVisiblePreferenceKey))
        await restored.close()
        await model.close()

        // The visibility setter also persists across fresh models. A fixture launch replaces the
        // preferences with its own, so this uses a plain launch.
        let setterPreferences = WiltedMacTestPreferences.ephemeral()
        let first = WiltedMacModel(arguments: [], preferences: setterPreferences)
        XCTAssertTrue(first.isSidebarVisible, "setter round trip: shown by default")
        first.isSidebarVisible = false
        let afterHide = WiltedMacModel(arguments: [], preferences: setterPreferences)
        XCTAssertFalse(afterHide.isSidebarVisible, "setter round trip: hidden persists")
        first.isSidebarVisible = true
        let afterShow = WiltedMacModel(arguments: [], preferences: setterPreferences)
        XCTAssertTrue(afterShow.isSidebarVisible, "setter round trip: shown persists")
        await afterShow.close()
        await afterHide.close()
        await first.close()
    }

    func testTheButtonAndTheShortcutBothToggleTheSidebarThroughOneModelAction() async throws {
        let model = WiltedMacModel(arguments: fixture,
            stateDirectoryOverride: wiltedTemporaryDirectory("shell-layout-toggle"),
            preferences: WiltedMacTestPreferences.ephemeral())
        await model.fixtureInstallTask?.value
        await model.fixturePodcastInstallTask?.value
        await model.waitForLifetimeStatisticsForTesting()
        do {
            XCTAssertEqual(model.sidebarToggleTitle, "Use compact navigation")
            model.toggleSidebar()
            XCTAssertFalse(model.isSidebarVisible)
            XCTAssertEqual(model.sidebarToggleTitle, "Show destination labels")
            model.toggleSidebar()
            XCTAssertTrue(model.isSidebarVisible)

            let root = try WiltedMacHeadless.viewSource("WiltedMacRootView.swift")
            XCTAssertEqual(WiltedMacHeadless.occurrences(of: "model.toggleSidebar()", in: root), 1, "the toolbar button")
            XCTAssertTrue(root.contains(".accessibilityLabel(model.sidebarToggleTitle)"), "the control is labelled")
            XCTAssertTrue(root.contains("\"wilted-sidebar-toggle\""))
            XCTAssertTrue(root.contains("var sidebarToggleContent: some View"))
            XCTAssertTrue(root.contains("var wordmarkContent: some View"))
            XCTAssertEqual(WiltedMacHeadless.occurrences(of: "WiltedWordmark(height: 16)", in: root), 1)
            XCTAssertEqual(WiltedMacHeadless.occurrences(of: "wordmarkContent", in: root), 3,
                           "both availability branches use the shipping content seam")
            let sidebar = try WiltedMacHeadless.viewSource("WiltedMacSidebar.swift")
            XCTAssertTrue(sidebar.contains("func row(_ destination: WiltedMacNavigation) -> some View"))
            XCTAssertFalse(sidebar.contains("private func row("))
            let app = try String(
                contentsOf: WiltedMacHeadless.sourceRoot().appendingPathComponent("WiltedMac/WiltedMacApp.swift"),
                encoding: .utf8)
            XCTAssertTrue(app.contains("CommandGroup(replacing: .sidebar)"), "the system command has no split view to act on")
            XCTAssertTrue(app.contains("model.queueUI.pickerPresented.toggle()"))
            XCTAssertTrue(app.contains(".keyboardShortcut(\"s\", modifiers: [.control, .command])"), "⌃⌘S")
            XCTAssertFalse(app.contains("SidebarCommands()"))
            XCTAssertFalse(root.contains("NavigationSplitView {") || root.contains("NavigationSplitView("), "the custom column stays")
            let sidebarKey = WiltedMacModel.sidebarVisiblePreferenceKey
            XCTAssertEqual(sidebarKey, "wilted.navigation.sidebar.visible")
        } catch {
            await model.close()
            throw error
        }
        await model.close()
    }

    func testNotesReturnsBothFocusChannelsToThePersistentMoreButton() throws {
        let player = try WiltedMacHeadless.viewSource("WiltedMacPlayerContent.swift")
        let start = try XCTUnwrap(player.range(of: "private var more: some View"))
        let popover = try XCTUnwrap(player.range(of: ".popover(isPresented: $showingMore)", range: start.upperBound..<player.endIndex))
        let button = player[start.upperBound..<popover.lowerBound]
        XCTAssertTrue(button.contains(#"Button("More")"#))
        XCTAssertTrue(button.contains(".focused($keyboardFocus, equals: .notes)"))
        XCTAssertTrue(button.contains(".accessibilityFocused($accessibilityFocus, equals: .notes)"))
        let request = try XCTUnwrap(player.range(of: ".task(id: focusRequest)"))
        let end = try XCTUnwrap(player.range(of: "\n        }", range: request.upperBound..<player.endIndex))
        let restore = player[request.upperBound..<end.lowerBound]
        XCTAssertTrue(restore.contains("keyboardFocus = focusRequest"))
        XCTAssertTrue(restore.contains("accessibilityFocus = focusRequest"))
        let reader = try WiltedMacHeadless.viewSource("WiltedMacQueueReader.swift")
        XCTAssertTrue(reader.contains(".onExitCommand(perform: close)"))
        XCTAssertTrue(reader.contains("Button(action: close)"))
        let root = try WiltedMacHeadless.viewSource("WiltedMacRootView.swift")
        XCTAssertTrue(root.contains("playerFocusRequest = section == nil ? (playerPresentation ?? model.readerSection) : nil"))
    }

    func testQueueWindowAtMinimumAndWorkBreakpoints() async throws {
        let model = await makeRootModel()
        addTeardownBlock { await model.close() }
        XCTAssertEqual(WiltedMacLarderLayout.workWidth(1280, scale: .standard), 355.2, accuracy: 1)
        XCTAssertEqual(model.queuePresentation.nextID, "queue-1")
        for scale in [WiltedTheme.TextScale.standard, .largest] {
            model.setTextScale(scale)
            let split = WiltedMacShellLayout.sidePaneMinimumWidth(scale: scale)
            let labels = WiltedMacShellLayout.fullSidebarMinimumWidth(scale: scale)
            let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            for width in [minimum, split - 1, split, split + 1, labels - 1, labels, labels + 1, 1280] {
                let height: CGFloat = width == minimum ? 592 : 752
                let image = try WiltedMacHeadless.render(WiltedMacRootView(model: model),
                    size: CGSize(width: width, height: height))
                XCTAssertEqual(image.pixelsWide, Int(width))
                XCTAssertEqual(image.pixelsHigh, Int(height))
                let task = NSRect(x: 0, y: 230, width: width * 0.65, height: height - 250)
                XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: image, region: task), 8)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "queue-\(scale)-\(Int(width))x\(Int(height))"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    /// NSHostingView excludes title-bar chrome. Host each actual ToolbarItem
    /// label and action in its production order, above the mounted root.
    func testQueueTasksWithEligiblePlayerAndToolbarContents() async throws {
        let (model, backend, episode) = makePlaybackCommandModel()
        addTeardownBlock { await model.close() }
        await loadPausedThroughOwner(model, episode)
        await model.waitForPlaybackPresentationForTesting()
        XCTAssertTrue(model.offersQueueClip && model.offersAdFeedback)
        let artwork = try XCTUnwrap(model.larderDemoArtworkURL())
        let rows = (1...18).map { index in
            WiltedMacEpisode(id: "ready-\(index)",
                title: index == 1 ? "Where the tide turns" : "The last ship across the inland sea · \(index)",
                feedTitle: "Field Notes", summary: "A night by the water.", artworkURL: index % 3 == 1 ? artwork : nil,
                releasedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 1482,
                playbackSeconds: 0, downloadState: index > 12 ? .notDownloaded : .completed,
                preparationState: index > 12 ? .notPrepared : .prepared(summary: "Ready"))
        }
        model.episodes = [episode] + rows
        model.episodes[3].preparationState = .failed("Worker interrupted")
        model.preparationFailureCauses[model.episodes[3].id] = "Speech unavailable"
        model.episodes[4].preparationState = .preparing(stage: "Transcribing")
        model.episodes[5].downloadState = .downloading(received: 12, expected: 24)
        model.episodes[6].preparationState = .notPrepared
        model.podcastQueueIDs = [episode.id] + rows.prefix(12).map(\.id)
        model.navigationState.kept = [3, 4, 6, 2].map { .init(model.episodes[$0]) }
        model.currentTranscript = WiltedMacTranscript(availability: .available,
            text: "The tide is turning.", cues: [
                WiltedMacTranscriptCue(id: 0, startSeconds: 0, endSeconds: 6, text: "The tide is turning."),
                WiltedMacTranscriptCue(id: 1, startSeconds: 6, endSeconds: 10, text: "Watch the shoreline.")
            ], timingSource: "synced")
        let root = WiltedMacRootView(model: model)
        for scale in [WiltedTheme.TextScale.standard, .large, .largest] {
            model.setTextScale(scale)
            let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            let width = scale == .large ? 1280 : minimum
            let compact = WiltedMacShellLayout.resolve(windowWidth: width, scale: scale,
                sidebarVisible: model.isSidebarVisible).sidebar == .rail
            if width == 1280 { XCTAssertFalse(compact) }
            model.showsSidebarCounts = scale != .standard
            XCTAssertEqual(model.sidebarCount(for: .larder), model.showsSidebarCounts ? model.queuePresentation.readyIDs.count : nil)
            XCTAssertEqual(model.sidebarCount(for: .feeds), model.showsSidebarCounts ? model.feedsDecisionCount : nil)
            XCTAssertGreaterThanOrEqual(width, minimum)
            let size = CGSize(width: width, height: width == minimum ? 592 : 752)
            for (name, destination) in [("ready", WiltedMacNavigation.larder), ("feeds", .feeds),
                                        ("transcript", .feeds), ("settings", .settings)] {
                model.selectedNavigation = destination
                model.setReader(name == "transcript" ? .transcript : nil)
                if name == "transcript" { model.navigationState.reader?.follows = false }
                let content = VStack(spacing: 0) {
                    HStack {
                        if !compact { root.wordmarkContent }
                        root.destinationButton(compact: compact)
                        Spacer()
                        if !compact { WiltedMacQueueDestinations(model: model) }
                        Spacer()
                        WiltedMacQueueUtilities(model: model, compact: compact)
                        root.addButtonContent
                        root.settingsButtonContent
                    }
                    .padding(10)
                    Divider()
                    root
                }.background(Color.white)
                let host = WiltedMacHeadless.hosted(content, size: size)
                defer { host.window.contentView = nil }
                try await Task.sleep(for: .milliseconds(150))
                let image = try WiltedMacHeadless.snapshot(of: host.view)
                let attachment = XCTAttachment(data: try XCTUnwrap(image.representation(using: .png, properties: [:])),
                                               uniformTypeIdentifier: "public.png")
                attachment.name = "tasks-\(name)-\(Int(width))"
                attachment.lifetime = .keepAlways
                add(attachment)
                if name == "ready" || name == "feeds" {
                    var required = ["ad here", "save clip", "more"]
                    required += name == "ready" ? ["ready", "larder"] : ["keep", "skip"]
                    if !compact { required += ["larder", "feeds", "playlists", "notebook"] }
                    try assertVisible(required, in: image)
                }
                XCTAssertEqual(model.playback?.itemID?.rawValue, episode.id)
                XCTAssertFalse(backend.isPlaying)
            }
        }
    }

    private func assertVisible(_ labels: [String], in image: NSBitmapImageRep) throws {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = 0.004
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let words = (request.results ?? []).compactMap { line in
            line.topCandidates(1).first.map { ($0.string.lowercased(), line.boundingBox) }
        }
        let interior = CGRect(x: 0.004, y: 0.004, width: 0.992, height: 0.992)
        for label in labels {
            XCTAssertTrue(words.contains { $0.0.contains(label) && interior.contains($0.1) },
                          "\(label) at \(image.pixelsWide): \(words.map(\.0))")
        }
    }

    // MARK: Hosted root: the same transport on every destination

    /// One ready fixture model per test; the renders below switch its destination or sidebar state.
    private func makeRootModel() async -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: fixture, stateDirectoryOverride: wiltedTemporaryDirectory("shell-layout"),
            preferences: WiltedMacTestPreferences.ephemeral())
        await model.fixtureInstallTask?.value
        await model.fixturePodcastInstallTask?.value
        await model.waitForLifetimeStatisticsForTesting()
        model.episodes = (0..<240).map { index in
            var row = WiltedMacEpisode(id: "queue-\(index)",
                title: index == 0 ? "Where the tide turns" : (index == 1 ? "Night signals" : "Listening near the water · \(index)"),
                feedTitle: "Field Notes", summary: "", artworkURL: nil,
                releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
                durationSeconds: 1482, playbackSeconds: 0, downloadState: .completed,
                preparationState: .prepared(summary: "Ready"))
            row.publishedAt = row.releasedAt
            row.sourceDurationSeconds = 1482
            return row
        }
        model.episodes[7].downloadState = .downloading(received: 18, expected: 40)
        model.episodes[8].preparationState = .preparing(stage: "Transcribing")
        model.episodes[9].preparationState = .failed("Interrupted")
        model.episodes[10].preparationState = .notPrepared
        model.podcastQueueIDs = model.episodes.map(\.id)
        model.currentPodcastEpisodeID = "queue-0"
        model.isPodcastPlayback = true
        model.isNowPlaying = true
        model.playbackDurationSeconds = 1482
        model.playbackPositionSeconds = 522
        return model
    }

    private func renderRoot(
        _ model: WiltedMacModel, _ destination: WiltedMacNavigation, width: CGFloat, sidebarVisible: Bool = true,
        appearance: ColorScheme = .light
    ) throws -> NSBitmapImageRep {
        model.selectedNavigation = destination
        model.isSidebarVisible = sidebarVisible
        return try WiltedMacHeadless.render(
            WiltedMacRootView(model: model).environment(\.colorScheme, appearance), size: CGSize(width: width, height: 700))
    }

    private func bytes(_ bitmap: NSBitmapImageRep, in rect: NSRect) -> [UInt8] {
        guard let data = bitmap.bitmapData else { return [] }
        var out: [UInt8] = []
        for y in Int(rect.minY)..<min(Int(rect.maxY), bitmap.pixelsHigh) {
            let row = data + y * bitmap.bytesPerRow
            for x in Int(rect.minX)..<min(Int(rect.maxX), bitmap.pixelsWide) {
                out.append(contentsOf: (0..<bitmap.samplesPerPixel).map { row[x * bitmap.samplesPerPixel + $0] })
            }
        }
        return out
    }

    func testTransportIsPixelIdenticalOnEveryDestinationAtWideWidth() async throws {
        var panes: [[UInt8]] = []
        let model = await makeRootModel()
        do {
            for destination in destinations {
                let bitmap = try renderRoot(model, destination, width: 1_200)
                let region = NSRect(x: 0, y: 0, width: 1_200, height: 78)
                XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: bitmap, region: region), 3,
                                     "\(destination): the side pane drew")
                panes.append(bytes(bitmap, in: region))
            }
        } catch {
            await model.close()
            throw error
        }
        await model.close()
        XCTAssertTrue(panes.dropFirst().allSatisfy { $0 == panes[0] }, "one pane, same place, every destination")
    }

    func testTransportIsPixelIdenticalOnEveryDestinationAtNarrowWidth() async throws {
        var bars: [[UInt8]] = []
        let model = await makeRootModel()
        do {
            for destination in destinations {
                let bitmap = try renderRoot(model, destination, width: 900)
                let bar = NSRect(x: 0, y: 0, width: 900, height: 78)
                XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: bitmap, region: bar), 3,
                                     "\(destination): the bottom bar drew")
                bars.append(bytes(bitmap, in: bar))
            }
        } catch {
            await model.close()
            throw error
        }
        await model.close()
        XCTAssertTrue(bars.dropFirst().allSatisfy { $0 == bars[0] }, "one bar, same place, every destination")
    }

    /// Collapse gives the detail the labelled column's surplus width while
    /// retaining the navigation rail and the side player's placement.
    func testCollapsingTheSidebarKeepsItsRailAndPaneAtWideWidth() async throws {
        let iconModel = await makeRootModel()
        let scale = iconModel.textScale
        let fullThreshold = WiltedMacShellLayout.fullSidebarMinimumWidth(scale: scale)
        let width = fullThreshold + 100
        XCTAssertGreaterThanOrEqual(width, fullThreshold, "the render viewport must permit full labels at the actual model scale")
        let layout = WiltedMacShellLayout.resolve(windowWidth: width, scale: scale, sidebarVisible: false)
        XCTAssertEqual(layout.sidebar, .rail)
        XCTAssertEqual(layout.pane, .side)
        XCTAssertEqual(WiltedMacShellLayout.resolve(windowWidth: width, scale: scale).sidebar, .full)
        do {
            for appearance in [ColorScheme.light, .dark] {
                let expanded = try renderRoot(iconModel, .larder, width: width, appearance: appearance)
                let collapsed = try renderRoot(iconModel, .larder, width: width, sidebarVisible: false, appearance: appearance)
                XCTAssertEqual(collapsed.pixelsWide, Int(width))
                let transport = NSRect(x: 0, y: 0, width: width, height: 78)
                XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: collapsed, region: transport), 3)
                XCTAssertEqual(bytes(expanded, in: transport), bytes(collapsed, in: transport),
                               "collapsing navigation leaves the same transport")
                for (mode, bitmap) in [("expanded", expanded), ("collapsed", collapsed)] {
                    let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                                   uniformTypeIdentifier: "public.png")
                    attachment.name = "sidebar-\(mode)-wide-\(appearance == .dark ? "dark" : "light")"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                // Native List rows do not paint offscreen. Use the accepted shipping
                // row-content seam to prove glyphs separately from root geometry.
                let sidebar = WiltedMacSidebar(model: iconModel, mode: layout.sidebar) {
                    iconModel.selectedNavigation = $0
                }
                for destination in destinations {
                    sidebar.onSelect(destination)
                    XCTAssertEqual(iconModel.selectedNavigation, destination)
                    let row = sidebar.row(destination)
                        .frame(width: WiltedMacShellLayout.railWidth, height: 44)
                        .background(WiltedTheme.color(.page, scheme: appearance))
                        .environment(\.colorScheme, appearance)
                        .environment(\.wiltedTextScale, iconModel.textScale)
                    let bitmap = try WiltedMacHeadless.render(row,
                        size: CGSize(width: WiltedMacShellLayout.railWidth, height: 44))
                    XCTAssertEqual(bitmap.pixelsWide, 56)
                    let glyph = NSRect(x: 18, y: 9, width: 20, height: 26)
                    XCTAssertGreaterThan(WiltedMacHeadless.distinctColorCount(in: bitmap, region: glyph), 4,
                                         "\(destination): the collapsed shipping icon glyph painted")
                    let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                                   uniformTypeIdentifier: "public.png")
                    attachment.name = "sidebar-collapsed-icon-\(destination.rawValue)-\(appearance == .dark ? "dark" : "light")"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        } catch {
            await iconModel.close()
            throw error
        }
        await iconModel.close()
    }
}
