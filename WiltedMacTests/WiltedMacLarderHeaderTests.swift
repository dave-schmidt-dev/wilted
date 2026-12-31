import AppKit
import SwiftUI
import Vision
import XCTest
@testable import WiltedMac

/// The owner's real counts, projected without live downloads or the preview's extra article.
@MainActor
enum WiltedMacRealSizeLarderFixture {
    static func make(_ testCase: XCTestCase, _ name: String) -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: testCase.wiltedTemporaryDirectory(name),
            preferences: WiltedMacTestPreferences.ephemeral())
        model.articles = []
        model.selectedArticleID = nil
        model.currentPodcastEpisodeID = nil
        model.episodes = (0..<64).map { index in
            let download: WiltedMacEpisodeDownloadState
            let preparation: WiltedMacEpisodePreparationState
            switch index {
            case 0..<10: download = .completed; preparation = .prepared(summary: "Ready")
            case 10..<12: download = .completed; preparation = .notPrepared
            case 12..<21: download = .downloading(received: 25, expected: 100); preparation = .notPrepared
            default: download = .notDownloaded; preparation = .notPrepared
            }
            return WiltedMacEpisode(
                id: "real-header-\(index)",
                title: "A long episode title about the machines and people shaping tomorrow \(index)",
                feedTitle: "The Artificial Intelligence Daily Brief: Technology, Research and Practical News",
                summary: "", artworkURL: nil,
                releasedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 86_400),
                durationSeconds: 1_800, playbackSeconds: 0,
                downloadState: download, preparationState: preparation)
        }
        model.podcastQueueIDs = model.episodes.map(\.id)
        model.selectedNavigation = .larder
        model.larderFilter = .available
        model.larderGrouping = .status
        return model
    }
}

@MainActor
final class WiltedMacLarderHeaderTests: XCTestCase {
    private func lines(in bitmap: NSBitmapImageRep) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    private func attach(_ bitmap: NSBitmapImageRep, named name: String) throws {
        let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: bitmap.size))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func matches(_ pattern: String, in text: String) throws -> Int {
        try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            .numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// At small widths Work moves into a popover. Use the same scroll view in
    /// both forms and prove that the batch actions can be reached below active work.
    private func checkWork<V: View>(_ view: V, size: CGSize, name: String) async throws {
        let host = WiltedMacHeadless.hosted(view.background(Color.white), size: size)
        defer { host.window.contentView = nil }
        let scroll = try XCTUnwrap(WiltedMacHeadless.destinationScrollView(in: host.view))
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        let top = try WiltedMacHeadless.snapshot(of: host.view)
        try attach(top, named: "work-start-\(name)")
        let shown = try WiltedMacHeadless.recognizedLines(in: top, readEnglish: true).map(\.text).joined(separator: " ")
        XCTAssertEqual(try matches(#"Active work\D+9(?![0-9])"#, in: shown), 1, shown)
        XCTAssertTrue(shown.contains("Downloading 25%"), shown)
        let initial = clip.bounds.origin
        XCTAssertGreaterThan(document.bounds.height, clip.bounds.height)
        // Lazy rows can refine the document extent as they come into view.
        for _ in 0..<3 {
            let y = document.isFlipped ? document.bounds.maxY - clip.bounds.height : document.bounds.minY
            clip.scroll(to: NSPoint(x: document.bounds.minX, y: y))
            scroll.reflectScrolledClipView(clip)
            await Task.yield()
            host.view.layoutSubtreeIfNeeded()
            host.window.displayIfNeeded()
        }
        XCTAssertNotEqual(clip.bounds.origin, initial)
        let bottom = try WiltedMacHeadless.snapshot(of: host.view)
        try attach(bottom, named: "work-end-\(name)")
        let actions = try WiltedMacHeadless.recognizedLines(in: bottom, readEnglish: true).map(\.text).joined(separator: " ")
        XCTAssertEqual(try matches(#"Download all new\s*\(43\)"#, in: actions), 1, actions)
        XCTAssertEqual(try matches(#"Prepare all now\s*\(2\)"#, in: actions), 1, actions)
    }

    func testRealSizeLarderHeaderKeepsLabelsAndEachFactOnce() async throws {
        let model = WiltedMacRealSizeLarderFixture.make(self, "real-header-regression")
        model.setLastAutomationRefresh(Date().addingTimeInterval(-7_300))
        XCTAssertTrue(model.articles.isEmpty, "the preview article must not become a 65th row")
        XCTAssertEqual(model.podcastQueueIDs.count, 64)
        XCTAssertEqual(model.larderUnfilteredEpisodes(in: .playable).count, 10)
        XCTAssertEqual(model.larderUnfilteredEpisodes(in: .downloaded).count, 2)
        XCTAssertEqual(model.larderUnfilteredEpisodes(in: .available).count, 52)
        XCTAssertEqual(model.larderDownloadsInFlight.count, 9)
        XCTAssertEqual(model.larderDownloadableEpisodes.count, 43)
        let snapshot = model.queuePresentation
        XCTAssertEqual(snapshot.workCount, 54)
        XCTAssertEqual(snapshot.active.map(\.id), model.larderDownloadsInFlight.map(\.id))
        let section = try XCTUnwrap(snapshot.primarySections(filter: .available).first)
        XCTAssertEqual(section.items.map(\.id), model.larderDownloadableEpisodes.map(\.id))
        XCTAssertTrue(Set(section.items.map(\.id)).isDisjoint(with: snapshot.active.map(\.id)))
        let source = try WiltedMacHeadless.viewSource("WiltedMacLarderView.swift")
        XCTAssertTrue(source.contains(".popover(isPresented: popover) { workPopover(snapshot) }"))
        XCTAssertTrue(source.contains(".popover(isPresented: $showingFilters) { filterPopover(snapshot) }"))
        for scale in [WiltedTheme.TextScale.standard, .large] {
            model.setTextScale(scale)
            for width in [WiltedMacShellLayout.windowMinimumWidth(scale: scale), CGFloat(1400)] {
                model.isSidebarVisible = false
                let bitmap = try WiltedMacHeadless.render(
                    WiltedMacRootView(model: model), size: CGSize(width: width, height: 900), scale: 2)
                XCTAssertEqual(bitmap.pixelsWide, Int(width) * 2, "whole-window width has no external OCR padding")
                let text = try WiltedMacHeadless.recognizedLines(in: bitmap, readEnglish: true).map(\.text).joined(separator: " ")
                XCTAssertTrue(text.contains("Not downloaded"), "the complete group label remains visible: \(text)")
                let wide = width >= WiltedMacShellLayout.sidePaneMinimumWidth(scale: scale)
                let larder = WiltedMacLarderView(model: model, paneMode: wide ? .side : .bottom)
                let name = "\(Int(width))-\(scale.rawValue)"
                let filters = larder.filterPopover(snapshot).environment(\.wiltedTextScale, scale).background(Color.white)
                let size = NSHostingView(rootView: filters).fittingSize
                XCTAssertLessThanOrEqual(size.width, width)
                let popover = try WiltedMacHeadless.render(filters, size: size, scale: 2)
                try attach(popover, named: "queue-filters-\(name)")
                let labels = try WiltedMacHeadless.recognizedLines(in: popover, readEnglish: true).map(\.text).joined(separator: " ")
                XCTAssertEqual(try matches(#"Ready\s*:?\s*10(?![0-9])(?: episodes)?"#, in: labels), 1, labels)
                XCTAssertTrue(labels.contains("Mark all 43 completed"), labels)
                XCTAssertEqual(try matches("Last refreshed: 2 hours ago", in: labels), 1, labels)
                if wide {
                    XCTAssertEqual(try matches(#"Active work\D+9(?![0-9])"#, in: text), 1, text)
                    let column = WiltedMacLarderLayout.workWidth(width, scale: scale)
                    try await checkWork(larder.workList(snapshot).environment(\.wiltedTextScale, scale),
                                        size: CGSize(width: column, height: 900 - 2 * WiltedTheme.Spacing.small), name: name)
                } else {
                    XCTAssertEqual(try matches(#"Work\s+54(?![0-9])"#, in: text), 1, text)
                    let work = larder.workPopover(snapshot).environment(\.wiltedTextScale, scale)
                    let workSize = NSHostingView(rootView: work).fittingSize
                    XCTAssertLessThanOrEqual(workSize.width, width)
                    try await checkWork(work, size: workSize, name: name)
                }
                let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(bitmap.cgImage), size: bitmap.size))
                attachment.name = "real-header-\(Int(width))-\(scale.rawValue)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        model.setTextScale(.standard)
        for width in [CGFloat(520), CGFloat(1000)] {
            let larder = WiltedMacLarderView(model: model, paneMode: .bottom)
            let toolbar = try WiltedMacHeadless.render(
                larder.workBatchActions(colorScheme: .light).frame(width: width, height: 150, alignment: .topLeading)
                    .environment(\.wiltedTextScale, model.textScale)
                    .background(WiltedTheme.color(.page, scheme: .light)),
                size: CGSize(width: width, height: 150))
            try attach(toolbar, named: "actual-bulk-toolbar-\(Int(width))")
            let toolbarText = try lines(in: toolbar).joined(separator: " ")
            XCTAssertEqual(try matches("Download all new\\s*\\(43\\)", in: toolbarText), 1,
                           "the complete global action names all43 actionable rows: \(toolbarText)")
            let header = larder.groupHeader(section, colorScheme: .light)
            let bitmap = try WiltedMacHeadless.render(
                header.frame(width: width, height: 150, alignment: .topLeading)
                    .background(WiltedTheme.color(.page, scheme: .light)),
                size: CGSize(width: width, height: 150))
            try attach(bitmap, named: "available-group-header-\(Int(width))")
            let text = try lines(in: bitmap).joined(separator: " ")
            XCTAssertTrue(text.contains("Not downloaded"), "the actual group heading never truncates: \(text)")
            XCTAssertTrue(text.contains("Mark all 43 completed"),
                          "the actual group removal label is complete, including the 43 rows outside Active work: \(text)")
        }
        await model.close()
    }

    private func readerModel(_ name: String) -> WiltedMacModel {
        let model = WiltedMacRealSizeLarderFixture.make(self, name)
        let episode = WiltedMacEpisode(
            id: "reader-fixture", title: "Reader fixture", feedTitle: "Synthetic show", summary: "",
            notes: "Notes begin clearly.\n\n" + String(repeating: "More notes to keep this reader scrollable.\n", count: 30),
            artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 1_800, playbackSeconds: 0,
            downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        model.episodes = [episode]
        model.podcastQueueIDs = [episode.id]
        model.currentPodcastEpisodeID = episode.id
        return model
    }

    func testNotesFirstLineIsUnclippedAtMinimumReaderHeight() async throws {
        let model = readerModel("notes-first-line")
        for width in [CGFloat(420), CGFloat(480)] {
            let bitmap = try WiltedMacHeadless.render(
                WiltedMacNotesPanel(model: model)
                    .frame(width: width, height: 120, alignment: .topLeading)
                    .background(WiltedTheme.color(.page, scheme: .light)),
                size: CGSize(width: width, height: 120))
            XCTAssertEqual(bitmap.pixelsWide, Int(width))
            try attach(bitmap, named: "notes-direct-\(Int(width))-120")
            XCTAssertTrue(try lines(in: bitmap).contains { $0.contains("Notes begin clearly.") },
                          "the complete first feed-provided line remains visible")
            let windowWidth = WiltedMacShellLayout.windowMinimumWidth(scale: model.textScale) + width - 420
            let pane = try WiltedMacHeadless.render(
                WiltedMacHeadless.playerTask(model, .notes),
                size: CGSize(width: windowWidth, height: 700))
            try attach(pane, named: "notes-shipping-\(Int(windowWidth))-700")
            XCTAssertTrue(try lines(in: pane).contains { $0.contains("Notes begin clearly.") },
                          "the shipping player and reader do not clip the first Notes line")
            let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(pane.cgImage), size: pane.size))
            attachment.name = "notes-first-line-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        await model.close()
    }

    func testTranscriptReaderDoesNotRepeatItsOuterSectionTitle() async throws {
        let model = readerModel("transcript-heading")
        for synchronized in [false, true] {
            model.currentTranscript = WiltedMacTranscript(
                availability: .available, text: "Words from the episode remain readable.",
                cues: synchronized ? [.init(id: 0, startSeconds: 0, endSeconds: 10,
                    text: "Words from the episode remain readable.", speaker: nil)] : [])
            let view = VStack(alignment: .leading) {
                Text("Transcript")
                WiltedMacTranscriptPanel(model: model, viewportHeight: nil)
            }
            let bitmap = try WiltedMacHeadless.render(
                view.frame(width: 420, height: 200, alignment: .topLeading)
                    .background(WiltedTheme.color(.page, scheme: .light)),
                size: CGSize(width: 420, height: 200))
            try attach(bitmap, named: "transcript-\(synchronized ? "synced" : "untimed")-420-200")
            let recognized = try lines(in: bitmap)
            let text = recognized.joined(separator: " ")
            let standaloneHeadings = recognized.filter {
                $0.range(of: #"^\s*Transcript\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil
            }
            XCTAssertEqual(standaloneHeadings.count, 1,
                           "the mounted reader has one standalone section heading; search keeps its own placeholder: \(text)")
            XCTAssertTrue(text.contains("Words from the episode remain readable"),
                          "the selected reader does not hide untimed prose inside another disclosure: \(text)")
        }
        await model.close()
    }

    // MARK: Wide side column

    private let cueText = "Words stay readable."
    private let cueFragment = "Words stay readable"

    private func startPlaying(_ model: WiltedMacModel) {
        let episode = WiltedMacEpisode(
            id: "pane-playing", title: "Playing beside the queue", feedTitle: "Synthetic show", summary: "",
            artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 1_800, playbackSeconds: 0,
            downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        model.episodes.append(episode)
        model.currentPodcastEpisodeID = episode.id
        model.isPodcastPlayback = true
        model.currentTranscript = WiltedMacTranscript(
            availability: .available, text: cueText,
            cues: [.init(id: 0, startSeconds: 0, endSeconds: 10, text: cueText, speaker: nil)])
        model.selectedNavigation = .larder
    }

    private func idleModel(_ name: String) -> WiltedMacModel {
        let model = WiltedMacRealSizeLarderFixture.make(self, name)
        model.episodes = []
        model.podcastQueueIDs = []
        model.larderFilter = nil
        startPlaying(model)
        return model
    }

    /// The shared 64-row fixture. Nine rows download unless `active` is false, which leaves them waiting.
    private func mixedModel(_ name: String, active: Bool) -> WiltedMacModel {
        let model = WiltedMacRealSizeLarderFixture.make(self, name)
        model.larderFilter = nil
        if !active {
            for index in model.episodes.indices where model.episodes[index].downloadState.isInFlight {
                model.episodes[index].downloadState = .notDownloaded
            }
        }
        startPlaying(model)
        return model
    }

    private func larderText(
        _ model: WiltedMacModel, width: CGFloat = 1400, scale: WiltedTheme.TextScale = .standard,
        readerOpen: Bool = false, name: String
    ) throws -> String {
        model.setTextScale(scale)
        let wide = width >= WiltedMacShellLayout.sidePaneMinimumWidth(scale: scale)
        let bitmap = try WiltedMacHeadless.render(
            WiltedMacLarderView(model: model, paneMode: wide ? .side : .bottom, readerOpen: readerOpen)
                .environment(\.wiltedTextScale, scale)
                .background(WiltedTheme.color(.page, scheme: .light)),
            size: CGSize(width: width, height: 800), scale: 2)
        try attach(bitmap, named: name)
        return try lines(in: bitmap).joined(separator: " ")
    }

    private func resolved(
        wide: Bool = true, playing: Bool = true, workCount: Int = 0, attention: Bool = false,
        searching: Bool = false, choice: WiltedMacNavigationState.LarderPane? = nil, readerOpen: Bool = false
    ) -> WiltedMacLarderSidePane? {
        WiltedMacLarderSidePane.resolve(
            wide: wide, playing: playing, workCount: workCount, hasAttention: attention,
            searching: searching, choice: choice, readerOpen: readerOpen)
    }

    func testSidePaneChoiceIsQuietByDefaultAndAnExplicitChoiceWins() {
        XCTAssertNil(resolved(playing: false), "no empty column while nothing plays and no work exists")
        XCTAssertNil(resolved(wide: false, workCount: 5, attention: true), "narrow keeps the popover")
        XCTAssertEqual(
            resolved(playing: false, workCount: 3, choice: .transcript),
            WiltedMacLarderSidePane(content: .work, offersSwitch: false, mountsTranscript: false),
                       "without playback only Work makes sense, whatever was chosen")
        XCTAssertEqual(resolved(playing: false, searching: true)?.content, .work)
        XCTAssertEqual(
            resolved(workCount: 54),
            WiltedMacLarderSidePane(content: .transcript, offersSwitch: true, mountsTranscript: true),
                       "waiting items alone do not pull the reader away from the transcript")
        XCTAssertEqual(resolved(workCount: 0)?.offersSwitch, true, "the switch is offered with no work")
        XCTAssertEqual(resolved(workCount: 9, attention: true)?.content, .work)
        XCTAssertEqual(resolved(workCount: 9, searching: true)?.content, .work)
        XCTAssertEqual(resolved(workCount: 9, attention: true, choice: .transcript)?.content, .transcript)
        XCTAssertEqual(resolved(workCount: 0, choice: .work)?.content, .work)
        XCTAssertEqual(resolved(workCount: 9, searching: true, choice: .transcript)?.offersSwitch, true,
                       "search results stay one click away")
        let covered = resolved(workCount: 0, readerOpen: true)
        XCTAssertEqual(covered?.content, .transcript)
        XCTAssertEqual(covered?.mountsTranscript, false, "the full reader owns the only transcript")
        XCTAssertEqual(resolved(choice: .work, readerOpen: true)?.mountsTranscript, false)
    }

    func testSidePaneChoiceIsOptionalCodableAndToleratesOldOrUnknownData() throws {
        XCTAssertNil(WiltedMacNavigationState.restored(from: Data("{}".utf8)).larderPane)
        XCTAssertNil(WiltedMacNavigationState.restored(from: Data(#"{"larderPane":"sideways"}"#.utf8)).larderPane)
        let stored = try XCTUnwrap(#"{"larderPane":"transcript","menuFilter":"Ready"}"#.data(using: .utf8))
        XCTAssertEqual(WiltedMacNavigationState.restored(from: stored).larderPane, .transcript)
        var state = WiltedMacNavigationState()
        state.larderPane = .work
        let again = WiltedMacNavigationState.restored(from: try JSONEncoder().encode(state))
        XCTAssertEqual(again.larderPane, .work)
        XCTAssertEqual(again, state)
    }

    func testWideIdleLarderOffersWorkAndTranscriptAndKeepsEmptyQueueCopyLeft() async throws {
        let model = idleModel("pane-idle")
        XCTAssertEqual(model.queuePresentation.workCount, 0)
        XCTAssertTrue(model.hasCurrentPlayback)
        let text = try larderText(model, name: "pane-idle-transcript-1400")
        XCTAssertEqual(try matches(#"Work\s+(0|O)\b"#, in: text), 1, text)
        XCTAssertTrue(text.contains(cueFragment), "the live transcript opens beside the empty queue: \(text)")
        XCTAssertTrue(text.contains("Nothing in the queue yet"), "empty queue copy stays in the left column: \(text)")
        WiltedMacLarderView(model: model, paneMode: .side).choosePane(.work)
        let work = try larderText(model, name: "pane-idle-work-1400")
        XCTAssertTrue(work.contains("No jobs are running or waiting"), "an empty Work pane says so: \(work)")
        XCTAssertFalse(work.contains(cueFragment), "only one view is mounted: \(work)")
        XCTAssertFalse(work.contains("Download all") || work.contains("Prepare all"), work)
        XCTAssertEqual(try matches(#"Work\s+(0|O)\b"#, in: work), 1, work)
        await model.close()
    }

    func testWideMixedLarderSwitchesWorkAndTranscriptAndKeepsTheChoice() async throws {
        let active = mixedModel("pane-mixed-active", active: true)
        XCTAssertEqual(active.queuePresentation.workCount, 54)
        let work = try larderText(active, name: "pane-mixed-active-work-1400")
        XCTAssertEqual(try matches(#"Active work\D+9(?![0-9])"#, in: work), 1, work)
        XCTAssertEqual(try matches(#"Work\s+54(?![0-9])"#, in: work), 1, work)
        XCTAssertFalse(work.contains(cueFragment), work)
        let view = WiltedMacLarderView(model: active, paneMode: .side)
        view.choosePane(.transcript)
        let transcript = try larderText(active, name: "pane-mixed-active-transcript-1400")
        XCTAssertTrue(transcript.contains(cueFragment), "an explicit choice survives active work: \(transcript)")
        XCTAssertFalse(transcript.contains("Active work"), transcript)
        XCTAssertEqual(try matches(#"Work\s+54(?![0-9])"#, in: transcript), 1, transcript)
        // A direct Work reveal from Feeds arrives as the popover request and overrides the preference.
        active.queueUI.returnToFeeds = true
        active.navigationState.sideList = .work
        let saved = active.preferences.data(forKey: WiltedMacModel.navigationStatePreferenceKey)
        XCTAssertNil(WiltedMacNavigationState.restored(from: saved).sideList)
        let reveal = try larderText(active, name: "pane-mixed-reveal-work-1400")
        XCTAssertEqual(try matches(#"Active work\D+9(?![0-9])"#, in: reveal), 1, reveal)
        XCTAssertFalse(reveal.contains(cueFragment), reveal)
        XCTAssertEqual(active.navigationState.larderPane, .transcript, "opening a job leaves the preference alone")
        active.restoreNavigationState()
        XCTAssertNil(active.navigationState.sideList)
        XCTAssertEqual(active.navigationState.larderPane, .transcript)
        active.navigationState.sideList = .work
        XCTAssertFalse(view.workPopoverBinding(wide: false, wasWide: true).wrappedValue)
        XCTAssertTrue(view.workPopoverBinding(wide: false, wasWide: false).wrappedValue)
        view.choosePane(.transcript)
        XCTAssertNil(active.navigationState.sideList)
        active.larderKind = .articles
        view.choosePane(.work)
        let filtered = try larderText(active, name: "pane-filtered-work")
        XCTAssertTrue(filtered.contains("No work matches this filter"), filtered)
        await active.close()

        let quiet = mixedModel("pane-mixed-quiet", active: false)
        XCTAssertTrue(quiet.queuePresentation.active.isEmpty)
        XCTAssertEqual(quiet.queuePresentation.workCount, 54)
        let waiting = try larderText(quiet, name: "pane-mixed-quiet-transcript-1400")
        XCTAssertTrue(waiting.contains(cueFragment), "waiting items alone keep the transcript: \(waiting)")
        XCTAssertFalse(waiting.contains("Active work"), waiting)
        await quiet.close()
    }

    func testFullReaderSuppressesTheUnderlyingTranscript() async throws {
        let model = idleModel("pane-reader")
        let covered = try larderText(model, readerOpen: true, name: "pane-reader-open-1400")
        XCTAssertFalse(covered.contains(cueFragment), "no second transcript under the reader: \(covered)")
        XCTAssertEqual(try matches(#"Work\s+(0|O)\b"#, in: covered), 1, "the layout keeps its place: \(covered)")
        let root = try WiltedMacHeadless.viewSource("WiltedMacRootView.swift")
        XCTAssertTrue(root.contains("readerOpen: reader.wrappedValue != nil"))
        let larder = try WiltedMacHeadless.viewSource("WiltedMacLarderView.swift")
        XCTAssertEqual(larder.components(separatedBy: "WiltedMacTranscriptPanel(").count - 1, 1)
        XCTAssertTrue(larder.contains("else if pane.mountsTranscript"))
        let body = try XCTUnwrap(larder.components(separatedBy: "private func queueColumn").first)
        XCTAssertTrue(body.contains(".onChange(of: model.playerSubjectID) { follows = true }"))
        XCTAssertEqual(larder.components(separatedBy: "onChange(of: model.playerSubjectID").count, 2)
        let bitmap = try WiltedMacHeadless.render(
            WiltedMacHeadless.playerTask(model, .transcript), size: CGSize(width: 1400, height: 800), scale: 2)
        try attach(bitmap, named: "pane-reader-root-1400")
        let shown = try lines(in: bitmap).joined(separator: " ")
        XCTAssertEqual(WiltedMacHeadless.occurrences(of: cueFragment, in: shown), 1, shown)
        await model.close()
    }

    func testSwitchingThePaneKeepsTheQueueAndClearsSearchOnlyForANewSubject() async throws {
        let model = mixedModel("pane-live", active: false)
        model.isSidebarVisible = false
        let savedOrder = model.podcastQueueIDs
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        larder.choosePane(.transcript)
        let host = WiltedMacHeadless.hosted(WiltedMacRootView(model: model), size: CGSize(width: 1280, height: 760))
        defer { host.window.contentView = nil }
        model.currentTranscriptSearch.setQuery("Words")
        let image = try WiltedMacHeadless.snapshot(of: host.view)
        try attach(image, named: "pane-mounted-queue-1280")
        let text = try lines(in: image).joined(separator: " ")
        XCTAssertTrue(text.contains(cueFragment), text)
        larder.choosePane(.work)
        let work = try WiltedMacHeadless.snapshot(of: host.view)
        try attach(work, named: "pane-mounted-work-1280")
        XCTAssertTrue(try lines(in: work).joined(separator: " ").contains("Waiting"))
        XCTAssertEqual(model.currentTranscriptSearch.query, "Words")
        XCTAssertEqual(model.podcastQueueIDs, savedOrder)
        model.currentPodcastEpisodeID = try XCTUnwrap(savedOrder.first)
        await WiltedMacHeadless.eventually("a new recording clears the previous transcript search") {
            model.currentTranscriptSearch.query.isEmpty
        }
        await model.close()
    }

    func testNarrowLarderKeepsItsWorkButtonAndShowsNoSideColumn() async throws {
        let model = mixedModel("pane-narrow", active: true)
        let text = try larderText(model, width: 700, name: "pane-narrow-700")
        XCTAssertEqual(try matches(#"Work\s+54(?![0-9])"#, in: text), 1, text)
        XCTAssertFalse(text.contains(cueFragment), text)
        XCTAssertFalse(text.contains("Active work"), text)
        await model.close()
    }

    func testBothFollowControlsFitTheMinimumColumnWithTheWindowFont() async throws {
        let model = mixedModel("pane-width", active: false)
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let pane = WiltedMacLarderSidePane(content: .transcript, offersSwitch: true, mountsTranscript: true)
        for scale in [WiltedTheme.TextScale.standard, .largest] {
            model.setTextScale(scale)
            let width = WiltedMacLarderLayout.workWidth(1000, scale: scale)
            for follows in [true, false] {
                let bitmap = try WiltedMacHeadless.render(
                    larder.sidePane(pane, snapshot: model.queuePresentation, following: .constant(follows))
                        .environment(\.wiltedTextScale, scale)
                        .font(WiltedTheme.font(.body, scale: scale))
                        .frame(width: width, height: 600, alignment: .topLeading)
                        .padding(24).background(WiltedTheme.color(.page, scheme: .light)),
                    size: CGSize(width: width + 48, height: 648), scale: 2)
                try attach(bitmap, named: "pane-column-\(Int(width))-\(follows)")
                let text = try lines(in: bitmap).joined(separator: " ")
                XCTAssertEqual(try matches(#"Work\s+54(?![0-9])"#, in: text), 1, text)
                XCTAssertTrue(text.contains("Transcript"), text)
                XCTAssertTrue(text.contains(follows ? "Pause follow" : "Follow playback"), text)
                XCTAssertTrue(text.contains(cueFragment), text)
            }
        }
        await model.close()
    }
}
