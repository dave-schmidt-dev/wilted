import AppKit
import SwiftUI
import Vision
import XCTest
@testable import WiltedMac

/// The Larder row notes, the players' notes and date facts, the sort control and the episode-count
/// control, read from the text hosted views draw. These replace the Mac XCUITest assertions that opened a
/// popover, clicked the sort menu and drove the Episodes-listed picker.
@MainActor
final class WiltedMacEpisodeStatesHostedTests: XCTestCase {
    private let noNotes = "did not include show notes"

    private func episode(notes: String?, published: Date?, title: String = "Hosted episode") -> WiltedMacEpisode {
        var value = WiltedMacEpisode(
            id: "hosted-episode", title: title, feedTitle: "Show", summary: "",
            artworkURL: nil, releasedAt: Date(timeIntervalSince1970: 1_900_000_000), durationSeconds: 600,
            playbackSeconds: 0, downloadState: .completed, preparationState: .prepared(summary: "Ready"))
        value.notes = notes
        value.publishedAt = published
        return value
    }

    private func model(playing episode: WiltedMacEpisode) -> WiltedMacModel {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        model.installPlaybackStateForTesting(
            episode: episode, isPlaying: false, position: 0, duration: 600, queue: [episode.id])
        return model
    }

    private func text<V: View>(_ view: V, size: CGSize = WiltedMacHeadless.windowCanvas) throws -> String {
        try WiltedMacHeadless.recognizedText(view, size: size).joined(separator: "\n")
    }

    private func capturedText<V: View>(_ view: V, size: CGSize) throws -> (text: String, bitmap: NSBitmapImageRep) {
        let content = view.padding(24)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.white)
        let bitmap = try WiltedMacHeadless.render(content, size: size, scale: 2)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: "\n")
        return (text, bitmap)
    }

    /// Measure the actual button's natural height and read only its drawn title pixels.
    private func titleFacts<V: View>(_ view: V, name: String, width: CGFloat = 180) throws
        -> (height: CGFloat, lines: [String]) {
        let content = view.environment(\.colorScheme, .light).frame(width: width, alignment: .leading)
        let hosting = NSHostingView(rootView: content)
        hosting.layoutSubtreeIfNeeded()
        let height = hosting.fittingSize.height
        XCTAssertGreaterThan(height, 0)
        let bitmap = try WiltedMacHeadless.render(
            content.padding(16).background(WiltedTheme.color(.card, scheme: .light)),
            size: CGSize(width: width + 32, height: height + 32))
        let request = VNRecognizeTextRequest(); request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true; request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: XCTUnwrap(bitmap.cgImage)).perform([request])
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                       uniformTypeIdentifier: "public.png")
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        return (height, (request.results ?? []).sorted { $0.boundingBox.maxY > $1.boundingBox.maxY }
            .compactMap { $0.topCandidates(1).first?.string })
    }

    func testLarderTitleShowsASecondLineWhileOtherNotesTitlesKeepOne() throws {
        let value = episode(notes: "Notes", published: Date(), title: "Evening garden report Harvest tomorrow")
        let larder = try titleFacts(WiltedMacLarderEpisodeNotesTitle(episode: value), name: "larder-title-two-lines")
        let other = try titleFacts(WiltedMacEpisodeNotesTitle(
            episode: value, prefix: "wilted-feeds", isPresented: .constant(false)) { EmptyView() },
            name: "feeds-title-one-line")
        XCTAssertEqual(larder.lines.count, 2, "\(larder.lines)")
        XCTAssertTrue(larder.lines.last?.contains("tomorrow") == true, "the unique suffix reaches line two: \(larder.lines)")
        XCTAssertEqual(other.lines.count, 1, "\(other.lines)")
        XCTAssertFalse(other.lines.joined(separator: " ").contains("tomorrow"), "the old one-line title clips the suffix")
        XCTAssertGreaterThan(larder.height, other.height)
    }

    func testShortLarderTitleDoesNotReserveAnEmptySecondLine() throws {
        let value = episode(notes: "Notes", published: Date())
        let larder = try titleFacts(WiltedMacLarderEpisodeNotesTitle(episode: value), name: "larder-title-short")
        let other = try titleFacts(WiltedMacEpisodeNotesTitle(
            episode: value, prefix: "wilted-feeds", isPresented: .constant(false)) { EmptyView() },
            name: "feeds-title-short")
        // OCR may read the trailing info symbol as a stray letter.
        XCTAssertTrue(larder.lines.first?.hasPrefix("Hosted episode") == true, "\(larder.lines)")
        XCTAssertEqual(larder.lines.count, 1)
        XCTAssertEqual(larder.height, other.height, accuracy: 0.5, "short titles retain their natural one-line height")
    }

    func testRowNotesPopoverShowsTheEpisodesNotesOrTheExplicitEmptyState() throws {
        let popover = CGSize(width: 420, height: 360)
        let withNotes = try text(
            WiltedMacEpisodeNotes(episode: episode(notes: "Exact notes for this one", published: Date()),
                                  prefix: "wilted-larder") { EmptyView() }, size: popover)
        XCTAssertTrue(withNotes.contains("Hosted episode"), withNotes)
        XCTAssertTrue(withNotes.contains("Exact notes"), withNotes)
        XCTAssertFalse(withNotes.contains(noNotes))

        for empty in [nil, ""] {
            let shown = try text(
                WiltedMacEpisodeNotes(episode: episode(notes: empty, published: Date()), prefix: "wilted-larder") {
                    EmptyView()
                }, size: popover)
            XCTAssertTrue(shown.contains(noNotes), "notes \(empty ?? "nil"): \(shown)")
        }
    }

    func testRowTitleIsTheButtonThatOpensNotes() throws {
        let value = episode(notes: "Notes", published: Date())
        let owner = model(playing: value)
        let row = WiltedMacLarderView(model: owner, paneMode: .side)
            .larderRow(value, position: 1, count: 1, showsGroupName: false)
        let shown = try text(row, size: CGSize(width: 520, height: 100))
        XCTAssertTrue(shown.contains("Hosted episode"), shown)
        let source = try WiltedMacHeadless.viewSource("WiltedMacEpisodeNotes.swift")
        XCTAssertTrue(source.contains(".accessibilityLabel(\"Show notes for \\(title)\")"))
        XCTAssertTrue(source.contains(".accessibilityIdentifier(\"\\(prefix)-show-notes-\\(id)\")"))
        XCTAssertTrue(source.contains(".wiltedTextLink(.symbol(\"info.circle\"))"), "every row title shares the text-link treatment")
        XCTAssertFalse(source.contains(".buttonStyle(.plain)"))
        XCTAssertFalse(source.contains(".underline(isHovering)"),
                       "the cue holds at rest rather than only under the pointer")
        let rows = try WiltedMacHeadless.viewSource("WiltedMacLarderView+Rows.swift")
        XCTAssertTrue(rows.contains("source: model.episodeInfoSource(id: episode.id, showTitle: episode.feedTitle)"))
        XCTAssertTrue(rows.contains("WiltedMacEpisodeNotesTitle(episode: episode, prefix: \"wilted-larder\", isPresented: $isPresented, titleLineLimit: 1)"))
        XCTAssertTrue(rows.contains("WiltedMacEpisodeNotes(episode: episode, prefix: \"wilted-larder\", source: source)"))
    }

    func testPlaybackNotesUseTheSameExplicitEmptyStateAsTheRow() throws {
        let size = CGSize(width: 600, height: 300)
        for empty in [nil, ""] {
            let shown = try text(
                WiltedMacNotesPanel(model: model(playing: episode(notes: empty, published: Date()))), size: size)
            XCTAssertTrue(shown.contains(noNotes), "notes \(empty ?? "nil"): \(shown)")
        }
        let shown = try text(
            WiltedMacNotesPanel(model: model(playing: episode(notes: "Real notes here", published: Date()))), size: size)
        XCTAssertTrue(shown.contains("Real notes"), shown)
        XCTAssertFalse(shown.contains(noNotes))
    }

    func testEveryPlayerStatesAMissingPublicationDateInsteadOfTheIntakeDate() throws {
        let intake = Date(timeIntervalSince1970: 1_900_000_000).formatted(date: .numeric, time: .omitted)
        let undated = model(playing: episode(notes: nil, published: nil))
        XCTAssertEqual(undated.currentEpisode?.presentation.playerSubtitleLabel, "Show - Publication date unknown")

        let surfaces: [(String, AnyView, CGSize)] = [
            ("side", AnyView(WiltedMacNowPlayingPane(model: undated, state: .constant(WiltedMacPaneState()))),
             CGSize(width: 420, height: 700)),
            ("bottom", AnyView(WiltedMacCompactPlayer(model: undated)), CGSize(width: 1100, height: 240)),
            ("full", AnyView(WiltedMacFullWindowPlayer(
                model: undated, presentation: .constant(nil), onSelect: { _ in }, onCollapse: { _ in })),
             WiltedMacHeadless.windowCanvas),
        ]
        for (name, view, size) in surfaces {
            // The side pane shares its header with Share, so at its narrowest the subtitle may wrap (never truncate).
            let captured = try capturedText(view, size: size)
            let attachment = XCTAttachment(
                data: try XCTUnwrap(captured.bitmap.representation(using: .png, properties: [:])),
                uniformTypeIdentifier: "public.png")
            attachment.name = "player-publication-date-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let shown = captured.text.replacingOccurrences(of: "\n", with: " ")
            XCTAssertTrue(shown.contains("Publication date unknown"), "\(name) player states the missing date: \(shown)")
            XCTAssertFalse(shown.contains(intake), "\(name) player must not show the intake date")
        }

        let publication = Date(timeIntervalSince1970: 1_700_000_000)
        let dated = model(playing: episode(notes: nil, published: publication))
        XCTAssertEqual(
            dated.currentEpisode?.presentation.playerSubtitleLabel,
            "Show - " + publication.formatted(date: .numeric, time: .omitted))
    }

    func testSortControlNamesItselfAndShowsADirectionOnlyForACalculatedSort() throws {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        let larder = { try self.text(WiltedMacLarderView(model: model, paneMode: .side)) }
        var shown = try larder()
        XCTAssertTrue(shown.contains("Sort by: Custom"), shown)
        model.larderSort = .age
        shown = try larder()
        XCTAssertTrue(shown.contains("Sort by: Age"), shown)
        XCTAssertEqual(model.larderSortDirection, .ascending)
        model.larderSortDirection = .descending
        XCTAssertEqual(model.larderSortDirection.displayName, "Descending")
        XCTAssertEqual(WiltedMacLarderSort.presentationOptions.map(\.displayName), ["Length", "Age", "Alphabetical", "Custom"])

        // The direction button is shared across list pages; verify its policy there and its Larder wiring here.
        let source = try WiltedMacHeadless.viewSource("WiltedMacLarderView.swift")
        let controls = try WiltedMacHeadless.viewSource("WiltedMacEpisodeListSortControls.swift")
        XCTAssertTrue(controls.contains("if sort.canonical != .custom {"))
        XCTAssertTrue(controls.contains(".accessibilityLabel(\"\\(label) sort direction: \\(direction.displayName)\")"))
        XCTAssertTrue(controls.contains(".accessibilityIdentifier(\"\\(identifierPrefix)-sort-direction\")"))
        XCTAssertTrue(source.contains("WiltedMacEpisodeListSortControls("))
        XCTAssertTrue(source.contains("label: \"Larder\", identifierPrefix: \"wilted-larder\""))
        XCTAssertTrue(source.contains("sort: $model.larderSort, direction: $model.larderSortDirection"))
    }

    func testEpisodeCountControlOffersFiveTenAndCustomWithNumericInputOnlyForCustom() throws {
        let model = WiltedMacModel(arguments: [], preferences: WiltedMacTestPreferences.ephemeral())
        model.settingsSection = .newEpisodes
        let shown = try text(WiltedMacSettingsView(model: model), size: CGSize(width: 900, height: 1300))
        XCTAssertTrue(shown.contains("Episodes to list when adding a feed"), shown)
        XCTAssertFalse(shown.contains("Custom episodes"), "numeric input appears only for Custom")
        XCTAssertNil(WiltedAutomationSettings.validInitialEpisodeMetadataCount(0))
        XCTAssertNil(WiltedAutomationSettings.validInitialEpisodeMetadataCount(101))
        XCTAssertEqual(WiltedAutomationSettings.validInitialEpisodeMetadataCount(7), 7)
    }
}
