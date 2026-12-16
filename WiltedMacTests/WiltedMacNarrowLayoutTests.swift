import AppKit
import SwiftUI
import Vision
import XCTest
@testable import WiltedMac

/// The bottom-bar composition has to fit inside the window from `windowMinimumWidth` upward. It did not:
/// the scrubber row (a visible slider label, section buttons and a fixed-width volume slider) was wider
/// than the 496pt a minimum window leaves it, which pushed Share and the volume off the right edge.
@MainActor
final class WiltedMacNarrowLayoutTests: XCTestCase {
    /// One render of the minimum-width Larder answers both questions: each episode keeps its own date and
    /// the duration while the long title compresses, and the group's removal action stays complete.
    func testWholeMinimumWindowKeepsAuthorDateWhileLongTitleCompresses() async throws {
        let capture = try await minimumLarderCapture()
        for (visible, text) in capture.texts {
            let screen = visible ? "sidebar visible (automatic rail)" : "sidebar collapsed (collapsed rail)"
            for date in capture.releaseDates {
                XCTAssertEqual(text.components(separatedBy: date.formatted(date: .numeric, time: .omitted)).count - 1, 1,
                               "\(screen): each episode owns one date line; the article has a separate date: \(text)")
            }
            XCTAssertTrue(text.contains("1h 02m"), "\(screen): \(text)")
            XCTAssertTrue(text.contains("Remove all 10 from Larder"), "\(screen): \(text)")
        }
    }

    /// The recognized whole-window text at the minimum width, per sidebar visibility, and the episodes' dates.
    private struct MinimumLarderCapture {
        let texts: [(visible: Bool, text: String)]
        let releaseDates: [Date]
    }

    private func minimumLarderCapture() async throws -> MinimumLarderCapture {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts", "--wilted-ui-fixture-prepared"])
        model.setTextScale(.standard)
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        model.episodes = (1...9).map { index in
            WiltedMacEpisode(id: "minimum-\(index)", title: "An exceptionally long title that must yield space to author dates and complete controls \(index)", feedTitle: "Garden Radio", summary: "", artworkURL: nil,
                releasedAt: published.addingTimeInterval(Double(index) * 86_400), durationSeconds: 3723, playbackSeconds: 0,
                downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        }
        model.podcastQueueIDs = model.episodes.map(\.id); model.selectedNavigation = .larder
        let width = WiltedMacShellLayout.windowMinimumWidth(scale: .standard)
        XCTAssertEqual(width, 576)
        var texts: [(visible: Bool, text: String)] = []
        for visible in [true, false] {
            model.isSidebarVisible = visible
            let bitmap = try WiltedMacHeadless.render(WiltedMacRootView(model: model), size: CGSize(width: width, height: 1400))
            XCTAssertEqual(bitmap.pixelsWide, 576, "OCR receives the actual whole-window bitmap, without24pt helper padding")
            let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false; request.minimumTextHeight = 0.004
            try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
            texts.append((visible, (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")))
            for dark in [false, true] {
                let capture = dark ? try WiltedMacHeadless.render(WiltedMacRootView(model: model).environment(\.colorScheme, .dark), size: CGSize(width: width, height: 1400)) : bitmap
                let attachment = XCTAttachment(data: try XCTUnwrap(capture.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
                attachment.name = "formats-minimum-\(visible ? "automatic-rail" : "collapsed-rail")-\(dark ? "dark" : "light")"; attachment.lifetime = .keepAlways; add(attachment)
            }
        }
        return MinimumLarderCapture(texts: texts, releaseDates: model.episodes.map(\.releasedAt))
    }

    func testOneLineLarderTitlesKeepDatesAndControlsAcrossWholeWindowWidths() async throws {
        let model = await WiltedMacHeadless.model(self,
            ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts", "--wilted-ui-fixture-prepared"])
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        model.episodes = (1...3).map { index in
            WiltedMacEpisode(id: "three-line-\(index)", title: "Evening garden report Harvest tomorrow \(index)",
                feedTitle: "Garden Radio", summary: "", artworkURL: nil, releasedAt: published.addingTimeInterval(Double(index) * 86_400),
                durationSeconds: 3723, playbackSeconds: 0, downloadState: .completed,
                preparationState: .prepared(summary: "Ready"))
        }
        model.podcastQueueIDs = model.episodes.map(\.id); model.selectedNavigation = .larder
        for scale in [WiltedTheme.TextScale.standard, .large] {
            model.setTextScale(scale)
            let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            XCTAssertEqual(minimum, scale == .standard ? 576 : 672)
            for width in [minimum, CGFloat(1400)] {
                for visible in [true, false] {
                    model.isSidebarVisible = visible
                    let layout = WiltedMacShellLayout.resolve(windowWidth: width, scale: scale, sidebarVisible: visible)
                    XCTAssertEqual(layout.sidebar, visible ? (width == minimum ? .rail : .full) : .rail)
                    let size = CGSize(width: width, height: 1400)
                    let bitmap = try WiltedMacHeadless.render(WiltedMacRootView(model: model), size: size)
                    XCTAssertEqual(bitmap.pixelsWide, Int(width), "the actual whole window has no hidden OCR margin")
                    let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
                    request.usesLanguageCorrection = true; request.recognitionLanguages = ["en-US"]
                    request.minimumTextHeight = 0.004
                    try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
                    let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                    for episode in model.episodes {
                        XCTAssertEqual(text.components(separatedBy: episode.releasedAt.formatted(date: .numeric, time: .omitted)).count - 1, 1,
                                       "Each episode owns one date line; the article has a separate date: \(text)")
                    }
                    XCTAssertTrue(text.contains("1h 02m"), text)
                    XCTAssertTrue(text.contains("Remove all 4 from Larder"), text)
                    XCTAssertEqual(text.components(separatedBy: "Evening").count - 1, 3, "each one-line title remains visible: \(text)")
                    // The dark renders only fed attachments, never an assertion, so only the light capture is kept.
                    let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                        uniformTypeIdentifier: "public.png")
                    attachment.name = "larder-three-lines-\(scale)-\(Int(width))-\(layout.sidebar)-light"
                    attachment.lifetime = .keepAlways; add(attachment)
                }
            }
        }
        let rows = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        for identifier in ["wilted-larder-play-", "wilted-larder-remove-", "wilted-larder-metadata-"] {
            XCTAssertTrue(rows.contains(identifier), "existing row actions and metadata retain their identifiers")
        }
        XCTAssertTrue(rows.contains("WiltedMacLarderView.readyActionSlotWidth"))
        XCTAssertTrue(rows.contains("Self.trailingActionSlotsWidth"))
    }

    func testLongLarderRowsKeepThreeMetadataLinesAndActiveRowsShowBoundedLiveStatus() throws {
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("three-line-rows"),
                                   preferences: WiltedMacTestPreferences.ephemeral())
        model.setTextScale(.standard)
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let states: [(WiltedMacEpisodeDownloadState, WiltedMacEpisodePreparationState)] = [
            (.notDownloaded, .notPrepared), (.downloading(received: 25, expected: 100), .notPrepared),
            (.completed, .preparing(stage: "Transcribing")), (.completed, .prepared(summary: "Ready"))
        ]
        let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: .standard) - WiltedMacShellLayout.railWidth
        for (index, state) in states.enumerated() {
            let episode = WiltedMacEpisode(id: "three-line-\(index)",
                title: "Evening garden report with an exceptionally long title that must stay on a single line even at the minimum window width",
                feedTitle: "Garden Radio", summary: "", artworkURL: nil, releasedAt: published,
                durationSeconds: 3723, playbackSeconds: 0, downloadState: state.0, preparationState: state.1)
            model.installEpisodeForTesting(episode)
            for width in [minimum, CGFloat(1400)] {
                for active in [false, true] {
                    let view = WiltedMacLarderView(model: model, paneMode: .side)
                        .larderRow(episode, position: 1, count: 1, showsGroupName: active)
                    let size = CGSize(width: width, height: 200)
                    let recognitionCanvas = view.padding(24)
                        .frame(width: width, height: 200, alignment: .topLeading)
                        .background(Color.white)
                    let recognitionBitmap = try WiltedMacHeadless.render(recognitionCanvas, size: size, scale: 2)
                    let recognitionImage = try XCTUnwrap(recognitionBitmap.cgImage)
                    let textImage = recognitionImage.width > 2_048
                        ? try XCTUnwrap(recognitionImage.cropping(to: CGRect(
                            x: 0, y: 0, width: min(2_000, recognitionImage.width), height: recognitionImage.height)))
                        : recognitionImage
                    let lines = try WiltedMacHeadless.recognizedLines(in: NSBitmapImageRep(cgImage: textImage))
                    var baselines: [CGFloat] = []
                    for line in lines where !baselines.contains(where: { abs($0 - line.top) < 0.025 }) {
                        baselines.append(line.top)
                    }
                    guard let titleLine = lines.first(where: { $0.text.contains("Evening") }) else {
                        let attachment = XCTAttachment(
                            data: try XCTUnwrap(recognitionBitmap.representation(using: .png, properties: [:])),
                            uniformTypeIdentifier: "public.png")
                        attachment.name = "missing-larder-title-state-\(index)-\(Int(width))-\(active ? "active" : "larder")"
                        attachment.lifetime = .keepAlways
                        add(attachment)
                        XCTFail("title stays visible: state=\(index) width=\(width) active=\(active): \(lines)")
                        continue
                    }
                    let title = titleLine
                    XCTAssertEqual(lines.filter { $0.text.contains("Evening") }.count, 1, "one title line: \(lines)")
                    let publication = published.formatted(date: .numeric, time: .omitted)
                    if state.0.isInFlight || state.1.isRunning {
                        let expectedStatus = index == 1 ? "Downloading" : "Preparing"
                        let progress = index == 1 ? "25%" : "Transcribing"
                        let statusLines = lines.filter { $0.text.contains(expectedStatus) || $0.text.contains(progress) }
                        XCTAssertTrue((1...2).contains(statusLines.count),
                                      "live status remains bounded to two lines; state=\(index) width=\(width): \(lines)")
                        XCTAssertTrue((3...5).contains(baselines.count),
                                      "title, bounded status, and responsive facts fit within five lines; state=\(index) width=\(width): \(lines)")
                        let status = try XCTUnwrap(lines.first { $0.text.contains(expectedStatus) }, "live status stays visible: \(lines)")
                        XCTAssertGreaterThan(status.top, title.top + 0.025, "status follows the one-line title: \(lines)")
                        XCTAssertLessThan(status.top, 0.5, "status remains inside the rendered row: \(lines)")
                        let text = lines.map(\.text).joined(separator: " ")
                        XCTAssertTrue(text.contains(progress), "live progress is visible: \(lines)")
                        let sourceFacts = try XCTUnwrap(
                            lines.first { $0.text.contains("Garden Radio") && $0.text.contains("1h 02m") },
                            "active rows retain the show and source duration: \(lines)"
                        )
                        let date = try XCTUnwrap(lines.first { $0.text.contains(publication) },
                                                 "active rows retain the publication date: \(lines)")
                        XCTAssertGreaterThan(sourceFacts.top, status.top + 0.025,
                                             "source facts follow active status: \(lines)")
                        XCTAssertGreaterThanOrEqual(date.top, sourceFacts.top - 0.025,
                                                    "publication follows or shares the source-facts line: \(lines)")
                    } else {
                        XCTAssertEqual(baselines.count, 3, "state=\(index) width=\(width) active=\(active): \(lines)")
                        let date = try XCTUnwrap(lines.first { $0.text.contains(publication) })
                        let feed = try XCTUnwrap(lines.first { $0.text.contains("Garden Radio") })
                        XCTAssertGreaterThan(date.top, feed.top + 0.025, "date owns its third line: \(lines)")
                        XCTAssertTrue(lines.contains { $0.text.contains("1h 02m") }, "\(lines)")
                        XCTAssertFalse(lines.contains { $0.text.contains("Downloading") || $0.text.contains("Transcribing") }, "idle metadata has no active status: \(lines)")
                    }
                    let bitmap = try WiltedMacHeadless.render(view, size: CGSize(width: width, height: 200))
                    let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                                   uniformTypeIdentifier: "public.png")
                    attachment.name = "three-line-row-\(index)-\(Int(width))-\(active ? "active" : "larder")"
                    attachment.lifetime = .keepAlways; add(attachment)
                }
            }
        }
        let rows = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        XCTAssertTrue(rows.contains("titleLineLimit: 1"), "titles remain capped at one line")
        XCTAssertTrue(rows.contains(".lineLimit(2)"), "active status remains capped at two lines")
        for identifier in ["wilted-larder-active-status-", "wilted-larder-metadata-", "wilted-larder-date-",
                           "wilted-larder-play-", "wilted-larder-remove-"] {
            XCTAssertTrue(rows.contains(identifier), "status, metadata and action identifiers remain stable")
        }
    }

    /// The inbox row's title is the decision's context, so at an enlarged text
    /// size it may grow downward but Keep and Skip must stay on screen.
    func testFeedsRowAtTheLargestTextWrapsItsWholeTitleAndKeepsBothAnswers() async throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("feeds-largest-row"),
            preferences: WiltedMacTestPreferences.ephemeral())
        let title = "An exceptionally long episode title that must wrap at the largest text size and end with Zucchini"
        let episode = WiltedMacEpisode(
            id: "largest-feeds-row", title: title, feedTitle: "Garden Radio", summary: "",
            artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 3723, playbackSeconds: 0, downloadState: .completed,
            preparationState: .prepared(summary: "Ready"))
        let width = WiltedMacShellLayout.windowMinimumWidth(scale: .largest)
            - WiltedMacShellLayout.railWidth - WiltedMacLarderLayout.dividerWidth
            - 2 * WiltedTheme.Spacing.section
        XCTAssertEqual(width, 743, "the minimum window leaves this much reading width at the largest size")

        for font in WiltedTheme.ReadingFont.allCases {
            model.setReadingFont(font)
            let row = WiltedMacFeedsEpisodeRow(
                model: model, episode: episode, isSelected: false, setSelected: { _ in }
            )
            .environment(\.wiltedTextScale, .largest)
            .environment(\.wiltedReadingFont, font)
            let lines = try WiltedMacHeadless.recognizedLines(
                row, size: CGSize(width: width + 48, height: 500), readEnglish: true)
            let text = lines.map(\.text).joined(separator: " ")
            XCTAssertTrue(text.contains("Zucchini"), "the whole title wraps for \(font): \(text)")
            XCTAssertTrue(text.contains("Keep"), "Keep stays on screen for \(font): \(text)")
            XCTAssertTrue(text.contains("Skip"), "Skip stays on screen for \(font): \(text)")
            let bitmap = try WiltedMacHeadless.render(
                row, size: CGSize(width: width, height: 220), scale: 2)
            let attachment = XCTAttachment(
                data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                uniformTypeIdentifier: "public.png")
            attachment.name = "feeds-row-largest-\(font)-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        await model.close()
    }

    /// The standard Larder geometry is the established three lines. At the
    /// largest text size the same long title uses the height it needs, and the
    /// row's Play control is still painted inside the row.
    func testLarderRowAtTheLargestTextWrapsItsTitleWhileStandardStaysThreeLines() async throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("larder-largest-row"),
            preferences: WiltedMacTestPreferences.ephemeral())
        let title = "An exceptionally long episode title that must wrap at the largest text size and end with Zucchini"
        let episode = WiltedMacEpisode(
            id: "largest-larder-row", title: title, feedTitle: "Garden Radio", summary: "",
            artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 3723, playbackSeconds: 0, downloadState: .completed,
            preparationState: .prepared(summary: "Ready"))
        let width = WiltedMacShellLayout.windowMinimumWidth(scale: .largest)
            - WiltedMacShellLayout.railWidth - WiltedMacLarderLayout.dividerWidth
            - 2 * WiltedTheme.Spacing.section
        for font in WiltedTheme.ReadingFont.allCases {
            model.setReadingFont(font)
            let row = WiltedMacLarderView(model: model, paneMode: .side)
                .larderRow(episode, position: 1, count: 1, showsGroupName: false)
            let standardRow = row.environment(\.wiltedTextScale, .standard)
                .environment(\.wiltedReadingFont, font)
            let standardLines = try WiltedMacHeadless.recognizedLines(
                standardRow, size: CGSize(width: width + 48, height: 300), readEnglish: true)
            let standardText = standardLines.map(\.text).joined(separator: " ")
            XCTAssertEqual(Self.baselineCount(standardLines), 3,
                           "standard keeps title, show facts and date on three lines for \(font): \(standardText)")
            XCTAssertFalse(standardText.contains("Zucchini"), "the standard one-line title still clips its suffix")

            let largeRow = row.environment(\.wiltedTextScale, .largest)
                .environment(\.wiltedReadingFont, font)
            let largeLines = try WiltedMacHeadless.recognizedLines(
                largeRow, size: CGSize(width: width + 48, height: 500), readEnglish: true)
            let largeText = largeLines.map(\.text).joined(separator: " ")
            XCTAssertTrue(largeText.contains("Zucchini"), "the whole title wraps for \(font): \(largeText)")
            XCTAssertTrue(largeText.contains("1h 02m"), "the source duration stays visible: \(largeText)")
            // The glyph detector measures the actual 1x symbol in pixels, so its expected
            // Play-triangle dimensions and rightmost-row region stay in the same coordinate space.
            let bitmap = try WiltedMacHeadless.render(largeRow, size: CGSize(width: width, height: 260))
            let centers = renderedPlayIconCenters(in: bitmap)
            XCTAssertEqual(centers.count, 1, "the Play control is painted for \(font): \(centers)")
            if let play = centers.first {
                XCTAssertGreaterThanOrEqual(play.x, 0)
                XCTAssertLessThanOrEqual(play.x, CGFloat(width), "Play remains inside the row")
            }
            let attachment = XCTAttachment(
                data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                uniformTypeIdentifier: "public.png")
            attachment.name = "larder-row-largest-\(font)-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        await model.close()
    }

    private static func baselineCount(_ lines: [(text: String, top: CGFloat)]) -> Int {
        lines.reduce(into: [CGFloat]()) { baselines, line in
            if !baselines.contains(where: { abs($0 - line.top) < 0.025 }) { baselines.append(line.top) }
        }.count
    }

    func testLarderActionFramesAreEqualAcrossDownloadPreparingAndPlayableStates() throws {
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("action-frames"),
                                   preferences: WiltedMacTestPreferences.ephemeral())
        model.setTextScale(.standard)
        let states: [(WiltedMacEpisodeDownloadState, WiltedMacEpisodePreparationState)] = [
            (.notDownloaded, .notPrepared), (.downloading(received: 25, expected: 100), .notPrepared),
            (.completed, .preparing(stage: "Transcribing")), (.completed, .prepared(summary: "Ready"))
        ]
        var sizes: [CGSize] = []
        for (index, state) in states.enumerated() {
            let episode = WiltedMacEpisode(id: "action-frame-\(index)", title: "Action frame", feedTitle: "Show",
                summary: "", artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000), durationSeconds: 600, playbackSeconds: 0,
                downloadState: state.0, preparationState: state.1)
            let control = WiltedMacLarderView(model: model, paneMode: .side)
                .nextStepControl(episode, group: WiltedMacModel.larderGroup(for: episode))
                .environment(\.wiltedTextScale, .standard).fixedSize()
            let host = NSHostingView(rootView: control)
            host.layoutSubtreeIfNeeded()
            sizes.append(host.fittingSize)
        }
        let expected = try XCTUnwrap(sizes.first)
        XCTAssertGreaterThan(expected.width, 0); XCTAssertGreaterThan(expected.height, 0)
        for size in sizes.dropFirst() {
            XCTAssertEqual(size.width, expected.width, accuracy: 0.5, "\(sizes)")
            XCTAssertEqual(size.height, expected.height, accuracy: 0.5, "\(sizes)")
        }
    }

    func testReadyArticlePlayActionStartsTheLoadedAudio() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready"], suffix: "article-play-action")
        let article = try XCTUnwrap(model.articles.first)
        XCTAssertTrue(article.isReady)
        let before = try XCTUnwrap(model.playbackCheckpointStateForTesting())
        XCTAssertFalse(before.isPlaying)
        WiltedMacLarderArticleAction(model: model, article: article).play()
        await model.waitForPlaybackOperationForTesting()
        let after = try XCTUnwrap(model.playbackCheckpointStateForTesting())
        XCTAssertTrue(after.isPlaying, "The shipping Play action starts the loaded engine, not just the player view")
        XCTAssertEqual(model.selectedArticleID, article.id)
        await model.close()
    }

    func testLongArticleRowsHaveThreeLinesAndShareEpisodeActionFrames() throws {
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("article-three-lines"),
                                   preferences: WiltedMacTestPreferences.ephemeral())
        model.setTextScale(.standard)
        let published = Date(timeIntervalSince1970: 1_700_000_000)
        let episode = WiltedMacEpisode(id: "article-slot-reference", title: "Episode", feedTitle: "Show", summary: "",
            artworkURL: nil, releasedAt: published, durationSeconds: 3723, playbackSeconds: 0,
            downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        let referenceHost = NSHostingView(rootView: WiltedMacLarderView(model: model, paneMode: .side)
            .nextStepControl(episode, group: .playable).fixedSize())
        referenceHost.layoutSubtreeIfNeeded()
        let reference = referenceHost.fittingSize
        for ready in [false, true] {
            let article = WiltedMacArticle(id: "long-article", title: "An exceptionally long garden article title that must remain on one line at minimum width",
                source: "Garden Radio", url: URL(string: "https://example.test/article")!, isReady: ready,
                durationSeconds: 3723, createdAt: published)
            for width in [WiltedMacShellLayout.windowMinimumWidth(scale: .standard) - WiltedMacShellLayout.railWidth, CGFloat(1400)] {
                let row = WiltedMacArticleRow(model: model, article: article).environment(\.wiltedTextScale, .standard)
                let lines = try WiltedMacHeadless.recognizedLines(row, size: CGSize(width: width, height: 200))
                var baselines: [CGFloat] = []
                for line in lines where !baselines.contains(where: { abs($0 - line.top) < 0.025 }) { baselines.append(line.top) }
                XCTAssertEqual(baselines.count, 3, "ready=\(ready) width=\(width): \(lines)")
                let date = try XCTUnwrap(lines.first { $0.text.contains(published.formatted(date: .numeric, time: .omitted)) })
                let feed = try XCTUnwrap(lines.first { $0.text.contains("Garden Radio") })
                XCTAssertGreaterThan(date.top, feed.top + 0.025)
                XCTAssertTrue(lines.contains { $0.text.contains("1h 02m") }, "\(lines)")
                let bitmap = try WiltedMacHeadless.render(row, size: CGSize(width: width, height: 200))
                let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
                attachment.name = "article-three-lines-\(ready)-\(Int(width))"
                attachment.lifetime = .keepAlways; add(attachment)
                if ready {
                    let mixed = VStack(spacing: 0) {
                        WiltedMacLarderView(model: model, paneMode: .side)
                            .larderRow(episode, position: 1, count: 1, showsGroupName: false)
                        row
                    }
                    .environment(\.wiltedTextScale, .standard)
                    let mixedBitmap = try WiltedMacHeadless.render(mixed, size: CGSize(width: width, height: 200))
                    let centers = renderedPlayIconCenters(in: mixedBitmap)
                    XCTAssertEqual(centers.count, 2, "The actual mixed rows must render both Play triangles: \(centers)")
                    if centers.count == 2 {
                        XCTAssertEqual(centers[0].x, centers[1].x, accuracy: 1, "Episode and article primary actions share a column")
                    }
                    let mixedAttachment = XCTAttachment(data: try XCTUnwrap(mixedBitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
                    mixedAttachment.name = "mixed-row-action-column-\(Int(width))"
                    mixedAttachment.lifetime = .keepAlways; add(mixedAttachment)
                }
            }
            let host = NSHostingView(rootView: WiltedMacLarderArticleAction(model: model, article: article).fixedSize())
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, reference.width, accuracy: 0.5)
            XCTAssertEqual(host.fittingSize.height, reference.height, accuracy: 0.5)
        }
    }

    /// Reads the two solid right-pointing Play glyphs from native pixels, rather than measuring
    /// an outer frame that can stay equal while the action moves within a mixed row.
    private func renderedPlayIconCenters(in bitmap: NSBitmapImageRep) -> [CGPoint] {
        let width = bitmap.pixelsWide, height = bitmap.pixelsHigh
        var ink = Set<Int>()
        for y in 0..<height {
            for x in (width * 3 / 4)..<width {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                   max(color.redComponent, color.greenComponent, color.blueComponent) < 0.4 {
                    ink.insert(y * width + x)
                }
            }
        }
        var centers: [CGPoint] = []
        while let seed = ink.first {
            ink.remove(seed)
            var pending = [seed], component = [seed]
            while let point = pending.popLast() {
                let x = point % width, y = point / width
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                    where nx >= 0 && nx < width && ny >= 0 && ny < height {
                    let neighbor = ny * width + nx
                    if ink.remove(neighbor) != nil { pending.append(neighbor); component.append(neighbor) }
                }
            }
            let xs = component.map { $0 % width }, ys = component.map { $0 / width }
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max(),
                  (4...14).contains(maxX - minX + 1), (5...16).contains(maxY - minY + 1) else { continue }
            let spans = (minY...maxY).map { y in component.filter { $0 / width == y }.map { $0 % width }.sorted() }
            // A filled triangle has solid scan lines and a nearly vertical left edge. Circular
            // Remove outlines have holes; reorder lines and the menu dots are too short.
            guard spans.allSatisfy({ !$0.isEmpty && $0.count == $0.last! - $0.first! + 1 }),
                  spans.map({ $0.first! }).max()! - spans.map({ $0.first! }).min()! <= 2,
                  spans.first!.count < spans.map(\.count).max()!,
                  spans.last!.count < spans.map(\.count).max()! else { continue }
            centers.append(CGPoint(x: Double(minX + maxX) / 2, y: Double(minY + maxY) / 2))
        }
        return centers.sorted { $0.y < $1.y }
    }

    private let page = URL(string: "https://example.test/show/episode-1")!

    private func playingModel(link: URL?, navigation: WiltedMacNavigation = .larder) -> WiltedMacModel {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        let episode = WiltedMacEpisode(
            id: "narrow-episode", title: "An episode with a rather long title that keeps going", feedTitle: "A show",
            summary: "", artworkURL: nil, releasedAt: Date(), durationSeconds: 1_800, playbackSeconds: 60,
            downloadState: .completed, preparationState: .prepared(summary: "Ready"),
            feedURL: URL(string: "https://example.test/show.xml"), episodeLink: link)
        model.installPlaybackStateForTesting(episode: episode, isPlaying: false, position: 60, duration: 1_800)
        model.selectedNavigation = navigation
        return model
    }

    private struct BarWidthCase {
        let name: String
        let scale: WiltedTheme.TextScale
        let windowWidth: CGFloat
        let sidebar: WiltedMacSidebarMode
        let width: CGFloat
    }

    /// Derive the player viewport from the actual shell columns. The compact player adds its own
    /// horizontal inset; the OCR canvas must not add another margin inside that viewport.
    private var barWidths: [BarWidthCase] {
        WiltedTheme.TextScale.allCases.flatMap { scale -> [BarWidthCase] in
            let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: scale)
            let configurations: [(name: String, windowWidth: CGFloat, sidebarVisible: Bool)] = [
                ("\(scale) minimum, automatic rail", minimum, true),
                ("\(scale) minimum, collapsed rail", minimum, false),
                ("\(scale) minimum+44, automatic rail", minimum + 44, true),
            ]
            return configurations.map { configuration in
                let layout = WiltedMacShellLayout.resolve(
                    windowWidth: configuration.windowWidth, scale: scale,
                    sidebarVisible: configuration.sidebarVisible)
                let sidebarWidth = layout.sidebar == .rail
                    ? WiltedMacShellLayout.railWidth
                    : WiltedTheme.scaled(WiltedMacShellLayout.sidebarIdealWidth, scale: scale)
                return BarWidthCase(
                    name: configuration.name, scale: scale, windowWidth: configuration.windowWidth,
                    sidebar: layout.sidebar,
                    width: configuration.windowWidth - sidebarWidth - WiltedMacLarderLayout.dividerWidth)
            }
        }
    }

    private func recognizedPlayerLines<V: View>(
        _ view: V, size: CGSize, pixelScale: Int = 2, readEnglish: Bool = false
    ) throws -> [(text: String, top: CGFloat)] {
        let hostingView = NSHostingView(
            rootView: view.environment(\.colorScheme, .light)
                .frame(width: size.width, height: size.height, alignment: .topLeading))
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * pixelScale,
            pixelsHigh: Int(size.height) * pixelScale, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bitmapFormat: [], bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = readEnglish
        if readEnglish { request.recognitionLanguages = ["en-US"] }
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        let boxes = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { (text: $0.string, rect: observation.boundingBox) }
        }
        // Vision sometimes separates the elapsed and total times. Read neighboring boxes
        // left to right only when they share a baseline and are less than a text height apart.
        return boxes.map { left in
            guard left.text.hasSuffix(" of") else { return (left.text, 1 - left.rect.maxY) }
            let height = left.rect.height * size.height
            let neighbor = boxes.filter {
                let gap = ($0.rect.minX - left.rect.maxX) * size.width
                return gap >= 0 && gap < height && abs($0.rect.midY - left.rect.midY) * size.height < height / 3
            }.min { $0.rect.minX < $1.rect.minX }
            let text = left.text + (neighbor.map { " " + $0.text } ?? "")
            return (text, 1 - left.rect.maxY)
        }.sorted { $0.1 < $1.1 }
    }

    private func playerViewportWidth(
        windowWidth: CGFloat, scale: WiltedTheme.TextScale, sidebarVisible: Bool
    ) -> CGFloat {
        let layout = WiltedMacShellLayout.resolve(
            windowWidth: windowWidth, scale: scale, sidebarVisible: sidebarVisible)
        let sidebarWidth = layout.sidebar == .rail
            ? WiltedMacShellLayout.railWidth
            : WiltedTheme.scaled(WiltedMacShellLayout.sidebarIdealWidth, scale: scale)
        return windowWidth - sidebarWidth - WiltedMacLarderLayout.dividerWidth
    }

    private func bar(_ model: WiltedMacModel, scale: WiltedTheme.TextScale) -> some View {
        WiltedMacCompactPlayer(model: model).environment(\.wiltedTextScale, scale)
    }

    /// Every labelled control is drawn inside the bar at every width the bar can have. Before the fix the
    /// fixed-size scrubber row ran past the right edge, so the readout and the buttons were cut off.
    func testEveryBarControlIsDrawnInsideTheBarFromTheWindowMinimum() throws {
        // Share's text-fallback assertions below reuse the larder renders instead of drawing them again.
        var larderLines: [String: [(text: String, top: CGFloat)]] = [:]
        for link in [page, nil] {
            // The linked-page variant is rendered for the Larder only; Feeds draws the unlinked bar.
            for navigation in [WiltedMacNavigation.larder, .feeds] where link == nil || navigation == .larder {
                let model = playingModel(link: link, navigation: navigation)
                for available in barWidths {
                    XCTAssertEqual(available.sidebar, .rail, "\(available.name) retains the rail")
                    XCTAssertEqual(available.width,
                                   available.windowWidth - WiltedMacShellLayout.railWidth
                                       - WiltedMacLarderLayout.dividerWidth,
                                   "\(available.name) reserves the rail and split divider")
                    let lines = try recognizedPlayerLines(
                        bar(model, scale: available.scale), size: CGSize(width: available.width, height: 260),
                        pixelScale: 3, readEnglish: true)
                    if navigation == .larder { larderLines["\(link != nil)-\(available.name)"] = lines }
                    var expected = ["of 30:00", "Transcript", "Notes"]
                    if navigation != .larder { expected.append("Larder") }
                    for text in expected {
                        XCTAssertTrue(
                            lines.contains { $0.text.contains(text) },
                            "\(text) is drawn at \(available.name) (page: \(link != nil), \(navigation.rawValue)); OCR: \(lines.map(\.text))")
                    }
                }
            }
        }

        // The text fallback keeps the normal compact Share control inside the minimum-width bar.
        for available in barWidths {
            let lines = try XCTUnwrap(larderLines["false-\(available.name)"])
            let linkedLines = try XCTUnwrap(larderLines["true-\(available.name)"])
            XCTAssertEqual(lines.map(\.text), linkedLines.map(\.text),
                           "text sharing adds no wider warning at \(available.name)")
            XCTAssertTrue(lines.contains { $0.text.contains("Share") },
                          "a readable Share action remains at \(available.name): \(lines.map(\.text))")
            XCTAssertFalse(lines.contains { $0.text.contains("Playback position") },
                           "the scrubber's label is for assistive technology only")
        }
        XCTAssertNotNil(playingModel(link: page).currentPlaybackShareURL)
    }

    func testTheBarKeepsItsOneRowFormWhereTheWindowHasRoom() throws {
        let model = playingModel(link: page)
        let minimum = WiltedMacShellLayout.windowMinimumWidth(scale: .standard)
        let wideWindow = WiltedMacShellLayout.sidePaneMinimumWidth(scale: .standard) - 1
        let wideLayout = WiltedMacShellLayout.resolve(windowWidth: wideWindow, scale: .standard)
        XCTAssertEqual(wideLayout.pane, .bottom, "the compact player remains in the bottom bar at this width")
        let wideSize = CGSize(width: playerViewportWidth(
            windowWidth: wideWindow, scale: .standard, sidebarVisible: true), height: 220)
        let narrowSize = CGSize(width: playerViewportWidth(
            windowWidth: minimum, scale: .standard, sidebarVisible: true), height: 260)
        let wide = try recognizedPlayerLines(WiltedMacCompactPlayer(model: model), size: wideSize)
        let narrow = try recognizedPlayerLines(WiltedMacCompactPlayer(model: model), size: narrowSize)
        XCTAssertEqual(model.playbackProgressSpokenLabel, "1 minute of 30 minutes",
                       "the visible readout's exact duration remains available accessibly")
        XCTAssertTrue(wide.contains { $0.text.contains("1:00 of 30:0") },
                      "the visible wide readout and its row are recognized: \(wide.map(\.text))")
        XCTAssertTrue(wide.contains { $0.text.contains("Share with summary") },
                      "the wide player keeps the full action label: \(wide.map(\.text))")
        XCTAssertTrue(narrow.contains { $0.text.contains("Share") },
                      "the minimum-width player keeps a readable share label: \(narrow.map(\.text))")
        // Vision reports the vertical position as a fraction of the image; this is points.
        func top(_ lines: [(text: String, top: CGFloat)], _ label: String, in size: CGSize) throws -> CGFloat {
            try XCTUnwrap(lines.first { $0.text.contains(label) },
                          "\(label) is drawn in OCR output \(lines.map(\.text))").top * size.height
        }
        XCTAssertEqual(try top(wide, "Transcript", in: wideSize), try top(wide, "1:00 of 30:0", in: wideSize), accuracy: 12,
                       "wide: the scrubber's readout and the section buttons share a row")
        XCTAssertGreaterThan(
            try top(narrow, "Transcript", in: narrowSize), try top(narrow, "of 30:00", in: narrowSize) + 8,
            "narrow: the section buttons wrap beneath the scrubber")
    }

    /// The side pane is the narrowest playback surface: 420 points whatever
    /// the window. At the largest text and with either reading face, the
    /// whole-episode controls and reader row stay visible.
    func testTheNarrowestNowPlayingPaneKeepsActionsInsideAtLargestTextInBothFonts() async throws {
        XCTAssertTrue(WiltedReadingFontRegistry.registerBundledFont())
        let model = playingModel(link: page)
        model.setTextScale(.largest)
        let width = WiltedMacLarderLayout.paneWidth.lowerBound
        let size = CGSize(width: width, height: 900)
        for font in WiltedTheme.ReadingFont.allCases {
            model.setReadingFont(font)
            let pane = WiltedMacNowPlayingPane(model: model, state: .constant(WiltedMacPaneState()))
                .environment(\.wiltedTextScale, .largest)
                .environment(\.wiltedReadingFont, font)
                .frame(width: size.width, height: size.height)
            let bitmap = try WiltedMacHeadless.render(pane, size: size, scale: 2)
            let lines = try recognizedPlayerFrames(in: bitmap, size: size)
            let visibleText = lines.map(\.text).joined(separator: " ")
            let completion = try XCTUnwrap(lines.first { $0.text.contains("Mark completed") }, visibleText)
            let more = try XCTUnwrap(lines.first { $0.text == "More" || $0.text.contains("More") }, visibleText)
            let transcript = try XCTUnwrap(lines.first { $0.text.contains("Transcript") }, visibleText)
            let notes = try XCTUnwrap(lines.first { $0.text == "Notes" || $0.text.contains("Notes") }, visibleText)
            let speed = try XCTUnwrap(lines.first { $0.text.contains("Speed") }, visibleText)
            for (label, frame) in [
                ("Mark completed", completion.frame), ("More", more.frame), ("Transcript", transcript.frame),
                ("Notes", notes.frame), ("Speed", speed.frame),
            ] {
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(label) starts inside the pane for \(font): \(frame)")
                XCTAssertLessThanOrEqual(frame.maxX, width, "\(label) ends inside the pane for \(font): \(frame)")
                XCTAssertGreaterThanOrEqual(frame.minY, 0, "\(label) stays on screen for \(font): \(frame)")
                XCTAssertLessThanOrEqual(frame.maxY, size.height, "\(label) stays on screen for \(font): \(frame)")
            }
            XCTAssertLessThan(abs(completion.frame.midY - more.frame.midY), 6,
                              "Mark completed and More share the fitted action row for \(font): \(visibleText)")
            XCTAssertGreaterThan(more.frame.minX, completion.frame.maxX,
                                 "More has a separate visible slot after completion for \(font): \(visibleText)")
            XCTAssertLessThan(abs(transcript.frame.midY - notes.frame.midY), 6,
                              "both reading tabs stay on one row for \(font): \(visibleText)")
            XCTAssertLessThan(abs(transcript.frame.midY - speed.frame.midY), 6,
                              "Speed stays at the end of the reading row for \(font): \(visibleText)")
            XCTAssertTrue(visibleText.contains("More"), "More remains visible for \(font): \(visibleText)")

            let attachment = XCTAttachment(
                data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                uniformTypeIdentifier: "public.png")
            attachment.name = "now-playing-pane-largest-\(font)-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        await model.close()
    }

    private func recognizedPlayerFrames(
        in bitmap: NSBitmapImageRep, size: CGSize
    ) throws -> [(text: String, frame: CGRect)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return (text, CGRect(x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                                 width: box.width * size.width, height: box.height * size.height))
        }
    }
}
