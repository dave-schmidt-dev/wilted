import AppKit
import SwiftUI
import XCTest
import Vision
@testable import WiltedMac

@MainActor
final class WiltedMacFeedDetailsTests: XCTestCase {
    func testFeedNameOpensShowSettingsAndPencilStartsRenameSeparately() throws {
        let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        XCTAssertTrue(source.contains("Button { presentedSheet = .showSettings(subscription.id) }"))
        XCTAssertTrue(source.contains("Button { beginFeedName(subscription) }"))
        XCTAssertTrue(source.contains("wilted-podcast-feed-name-\\(subscription.id)"))
        XCTAssertTrue(source.contains("wilted-podcast-feed-rename-\\(subscription.id)"))
        XCTAssertTrue(source.contains("WiltedMacShowSettingsView(model: model, board: policyBoard, subscription: subscription)"))
    }

    /// Owner report: a subscription name opens Show settings but read as a static
    /// label until the pointer arrived. It now takes the shared text-link style,
    /// while the pencil beside it stays an ordinary, separately disabled button.
    func testFeedNameLooksLikeALinkBeforeHoverWhileRenameStaysAButton() throws {
        let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let linkStart = try XCTUnwrap(
            source.range(of: "Button { presentedSheet = .showSettings(subscription.id) } label: {"))
        let renameStart = try XCTUnwrap(
            source.range(of: "Button { beginFeedName(subscription) }", range: linkStart.upperBound..<source.endIndex))
        let link = String(source[linkStart.lowerBound..<renameStart.lowerBound])
        XCTAssertTrue(link.contains("Text(subscription.title)"), link)
        XCTAssertTrue(link.contains(".wiltedTextLink()"), "the name is a link before hover: \(link)")
        XCTAssertFalse(link.contains(".foregroundStyle("), "the native link tint must not be overridden: \(link)")
        XCTAssertTrue(link.contains(".help(\"Show settings\")"), link)
        XCTAssertTrue(link.contains(".accessibilityLabel(\"Settings for \\(subscription.title)\")"), link)
        XCTAssertTrue(link.contains(".accessibilityIdentifier(\"wilted-podcast-feed-name-\\(subscription.id)\")"), link)

        let renameEnd = try XCTUnwrap(source.range(of: "WiltedMacFeedCapacityLabel(", range: renameStart.upperBound..<source.endIndex))
        let rename = String(source[renameStart.lowerBound..<renameEnd.lowerBound])
        XCTAssertTrue(rename.contains(".buttonStyle(.borderless)"), "rename stays an ordinary button: \(rename)")
        XCTAssertTrue(rename.contains(".disabled(model.isFeedWritePending(subscription.id))"), rename)
        XCTAssertFalse(rename.contains(".wiltedTextLink()"), "the editable control must not become a link: \(rename)")
    }

    /// The narrow, largest-text row keeps its complete name in the flexible
    /// region before three trailing controls. The source binds unique spoken
    /// names and identifiers to four separate controls; the rendered title
    /// coordinate is checked independently of the text itself.
    func testFeedControlNamesAndTitleStayInTheirRegionsAtLargestText() throws {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("feed-row-largest"),
            preferences: WiltedMacTestPreferences.ephemeral())
        let title = "An exceptionally long subscription title that wraps and ends with Zucchini"
        let subscription = WiltedMacSubscription(
            id: "largest-feed-row", title: title,
            feedURL: URL(string: "https://feeds.example.test/largest.xml")!, episodeCount: 0,
            subscribedAt: Date(timeIntervalSince1970: 1_700_000_000), enabled: true)
        let width = WiltedMacShellLayout.windowMinimumWidth(scale: .largest)
            - WiltedMacShellLayout.railWidth - WiltedMacLarderLayout.dividerWidth
            - 2 * WiltedTheme.Spacing.section
        XCTAssertEqual(width, 743, "the minimum window leaves this much subscription width at the largest size")

        let row = WiltedMacFeedsView(model: model).feedRow(subscription)
            .environment(\.wiltedTextScale, .largest)
            .frame(width: width)
        let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let rowStart = try XCTUnwrap(source.range(of: "func feedRow(_ subscription: WiltedMacSubscription)"))
        let rowEnd = try XCTUnwrap(
            source.range(of: "@MainActor private func beginFeedName", range: rowStart.upperBound..<source.endIndex))
        let rowSource = String(source[rowStart.lowerBound..<rowEnd.lowerBound])
        let namesAndIDs = [
            (#".accessibilityLabel("Settings for \(subscription.title)")"#, #".accessibilityIdentifier("wilted-podcast-feed-name-\(subscription.id)")"#),
            (#".accessibilityLabel("Rename \(subscription.title)")"#, #".accessibilityIdentifier("wilted-podcast-feed-rename-\(subscription.id)")"#),
            (#".accessibilityLabel("Show episodes from \(subscription.title)")"#, #".accessibilityIdentifier("wilted-podcast-feed-enabled-\(subscription.id)")"#),
            (#".accessibilityLabel("Unsubscribe from \(subscription.title)")"#, #".accessibilityIdentifier("wilted-podcast-feed-unsubscribe-\(subscription.id)")"#),
        ]
        for (name, identifier) in namesAndIDs {
            XCTAssertTrue(rowSource.contains(name), "\(name) is missing from the feed row")
            XCTAssertTrue(rowSource.contains(identifier), "\(identifier) is missing from the feed row")
        }
        XCTAssertEqual(Set(namesAndIDs.map { $0.0 }).count, 4, "no two controls share a spoken name")
        for control in ["Button { presentedSheet", "Button { beginFeedName", "Toggle(\"Show episodes\"", "Button { feedRemoval.request"] {
            XCTAssertTrue(rowSource.contains(control), "\(control) is a separate hit target in the row")
        }
        XCTAssertTrue(rowSource.contains("HStack(spacing: WiltedTheme.Spacing.medium)"),
                      "the independent controls share one measured row")

        let size = CGSize(width: width + 48, height: 400)
        let capturedRow = row.padding(24)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.white)
        let bitmap = try WiltedMacHeadless.render(capturedRow, size: size, scale: 2)
        let lines = try recognizedLines(in: bitmap)
        let recognizedTitle = lines.filter { $0.text.contains("An exceptionally") || $0.text.contains("Zucchini") }
        XCTAssertTrue(recognizedTitle.contains { $0.text.contains("Zucchini") },
                      "the wrapped title's suffix stays visible: \(lines.map(\.text))")
        var firstTitleInkX: Int?
        let background = try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        let captureMarginPixels = 24 * 2
        for line in recognizedTitle {
            let frame = CGRect(
                x: line.bounds.minX * size.width - 24,
                y: (1 - line.bounds.maxY) * size.height - 24,
                width: line.bounds.width * size.width,
                height: line.bounds.height * size.height)
            XCTAssertGreaterThanOrEqual(frame.minX, -2,
                                        "Vision's box may slightly overhang the row; pixels are checked below: \(frame)")
            XCTAssertLessThan(frame.maxX, width - 90,
                              "the title's visible pixels stop before the trailing control column: \(frame)")

            let top = max(0, Int((1 - line.bounds.maxY) * CGFloat(bitmap.pixelsHigh)))
            let bottom = min(bitmap.pixelsHigh, Int((1 - line.bounds.minY) * CGFloat(bitmap.pixelsHigh)))
            for y in top..<bottom {
                for x in 0..<captureMarginPixels {
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    let contrast = max(abs(pixel.redComponent - background.redComponent),
                                       abs(pixel.greenComponent - background.greenComponent),
                                       abs(pixel.blueComponent - background.blueComponent))
                    if contrast > 0.02 { firstTitleInkX = min(firstTitleInkX ?? x, x) }
                }
            }
        }
        XCTAssertNotNil(firstTitleInkX, "the padded title region contains its rendered glyph pixels")
        XCTAssertGreaterThan(firstTitleInkX ?? 0, 0,
                             "the first glyph is captured inside the padded image, not clipped at its edge")
        let attachment = XCTAttachment(
            data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
            uniformTypeIdentifier: "public.png")
        attachment.name = "feed-controls-largest-\(Int(width))"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testBothFeedSheetsShareVisibleDoneCancelAction() throws {
        let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let start = try XCTUnwrap(source.range(of: ".sheet(item: $presentedSheet) {"))
        let sheetSource = source[start.upperBound...]
        let end = try XCTUnwrap(sheetSource.range(of: "/// The count keeps the established Off the list"))
        let sheet = String(sheetSource[..<end.lowerBound])

        XCTAssertEqual(sheet.components(separatedBy: "wilted-feed-sheet-done").count - 1, 1)
        XCTAssertTrue(sheet.contains("Button(\"Done\") { presentedSheet = nil }"))
        XCTAssertTrue(sheet.contains(".keyboardShortcut(.cancelAction)"))
        let done = try XCTUnwrap(sheet.range(of: "Button(\"Done\")")).lowerBound
        let destinationSwitch = try XCTUnwrap(sheet.range(of: "switch sheet")).lowerBound
        XCTAssertLessThan(done, destinationSwitch, "one shared Done action wraps both sheet destinations")
        XCTAssertTrue(sheet.contains("case let .showSettings(feedID):"))
        XCTAssertTrue(sheet.contains("case .history:"))
    }

    func testShowSettingsKeepsDetailsFactsAndHistoryOnTheSamePage() async throws {
        let model = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"], suffix: "feed-details"
        )
        addTeardownBlock { await model.close() }
        let subscription = try XCTUnwrap(model.subscriptions.first)
        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()

        let page = WiltedMacShowSettingsView(model: model, board: board, subscription: subscription)
        let header = try WiltedMacHeadless.recognizedText(page, size: CGSize(width: 900, height: 620))
        let ads = try WiltedMacHeadless.showSectionText(page, .ads)
        let lines = try recognizedLines(page.sectionContent(.details), size: CGSize(width: 800, height: 900))
        let recognizedText = (header + ads + lines.map(\.text)).joined(separator: "\n")
        let text = recognizedText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(text.contains(subscription.title), text)
        XCTAssertTrue(text.contains(subscription.feedURL.absoluteString), text)
        XCTAssertTrue(text.contains(subscription.publisherTitle ?? "Publisher not provided"), text)
        XCTAssertTrue(text.contains("Followed"), text)
        let globalRefresh = model.lastPodcastRefreshAt?.formatted(date: .complete, time: .standard) ?? "Never"
        XCTAssertTrue(text.contains(globalRefresh), text)
        let globalLabel = try XCTUnwrap(lines.first { words(in: $0.text).contains("global") }, recognizedText)
        let rowLines = lines.filter { abs($0.top - globalLabel.top) <= 0.035 }
        let rowWords = rowLines.reduce(into: Set<String>()) { $0.formUnion(words(in: $1.text)) }
        let refreshValueWords = words(in: globalRefresh)
        let rowText = rowLines.map(\.text).joined(separator: " ")
        for word in ["global", "podcast", "refresh"] + Array(refreshValueWords) {
            XCTAssertTrue(rowWords.contains(word), "\(word) in the Global podcast refresh fact row: \(rowText)")
        }
        let valueLine = try XCTUnwrap(rowLines.first { refreshValueWords.isSubset(of: words(in: $0.text)) }, rowText)
        for labelLine in rowLines where
            ["global", "podcast", "refresh"].contains(where: { words(in: labelLine.text).contains($0) })
                && !refreshValueWords.isSubset(of: words(in: labelLine.text)) {
            XCTAssertLessThan(labelLine.bounds.midX, valueLine.bounds.midX, "label stays left of its value: \(rowText)")
        }
        XCTAssertFalse(text.contains("Last refreshed: Last refreshed"), text)
        XCTAssertTrue(text.contains("Remove ads"), text)
        XCTAssertTrue(text.contains("Default:"), text)
        XCTAssertTrue(text.contains("Details"), text)
        XCTAssertTrue(text.contains("Episode history"), text)
    }

    func testRenameSubmissionClosesImmediatelyAndFailureRestoresDraftAndError() throws {
        let subscription = WiltedMacSubscription(
            id: "fixture-feed", title: "Fixture feed",
            feedURL: URL(string: "https://feeds.example.test/show.xml")!, episodeCount: 0,
            subscribedAt: Date(timeIntervalSince1970: 1_700_000_000), enabled: true
        )
        var interaction = WiltedMacFeedRenameInteraction()
        interaction.begin(subscription)
        interaction.update(subscription.id, text: "A new name")

        let submitted = interaction.submit(subscription.id)
        XCTAssertEqual(submitted, "A new name")
        XCTAssertNil(interaction.drafts[subscription.id], "the editor closes before asynchronous persistence starts")

        let submittedName = try XCTUnwrap(submitted)
        interaction.restoreFailure(subscription, text: submittedName, error: "Could not save. Try again.")
        XCTAssertEqual(interaction.drafts[subscription.id]?.text, "A new name")
        XCTAssertEqual(interaction.drafts[subscription.id]?.error, "Could not save. Try again.")
        XCTAssertFalse(interaction.drafts[subscription.id]?.isSaving ?? true)

        let source = try WiltedMacHeadless.viewSource("WiltedMacFeedsView.swift")
        let submitRange = try XCTUnwrap(source.range(of: "private func submitFeedName"))
        let submitBody = source[submitRange.lowerBound...]
        XCTAssertLessThan(
            try XCTUnwrap(submitBody.range(of: "feedRenameInteraction.submit")).lowerBound,
            try XCTUnwrap(submitBody.range(of: "Task {")).lowerBound
        )
    }

    func testCapacityFailureIsVisibleAndRetryDoesNotLeaveTheBoardLoading() async throws {
        enum ExpectedFailure: LocalizedError {
            case open
            var errorDescription: String? { "Fixture store failure" }
        }

        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("feed-capacity-failure"),
            storeBootstrap: { _ in throw ExpectedFailure.open },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let board = WiltedMacFeedPolicyBoard(model: model)
        await board.reload()
        XCTAssertFalse(board.isLoading)
        XCTAssertNotNil(board.loadFailureMessage)
        XCTAssertFalse(board.isLoaded("missing-feed"), "a read failure must not resolve to default capacity")
        let subscription = WiltedMacSubscription(
            id: "missing-feed", title: "Missing feed", feedURL: URL(string: "https://example.test/feed.xml")!,
            episodeCount: 0, subscribedAt: Date(timeIntervalSince1970: 1_700_000_000), enabled: true
        )
        let capacity = try WiltedMacHeadless.recognizedText(
            WiltedMacFeedCapacityLabel(board: board, subscription: subscription),
            size: CGSize(width: 360, height: 80)
        )
        XCTAssertTrue(capacity.contains("Settings unavailable"), "the failure is visible instead of a default count")

        await board.retryReload()
        XCTAssertFalse(board.isLoading)
        let failure = try XCTUnwrap(board.loadFailureMessage, "the failed retry stays visible")
        let details = try WiltedMacHeadless.recognizedLines(
            WiltedMacShowSettingsView(model: model, board: board, subscription: subscription).loadStatus,
            size: CGSize(width: 1000, height: 180), readEnglish: true
        ).map(\.text).joined(separator: " ")
        // OCR can drop a sentence's closing period, so match the message without it.
        let visibleFailure = failure.hasSuffix(".") ? String(failure.dropLast()) : failure
        XCTAssertTrue(details.contains(visibleFailure), "actual safe startup error should be visible: \(details)")
        XCTAssertTrue(details.contains("Retry settings"), details)
    }

    func testFeedSettingsReadFailureIsPlainAndHidesErrorDetails() async throws {
        let model = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"], suffix: "feed-settings-read-failure"
        )
        addTeardownBlock { await model.close() }
        let subscription = try XCTUnwrap(model.subscriptions.first)
        let board = WiltedMacFeedPolicyBoard(model: model)
        board.afterFeedPolicyReadHookForTesting = { _ in
            throw URLError(.notConnectedToInternet, userInfo: [
                NSURLErrorFailingURLStringErrorKey: "https://feeds.example.test/x?token=SECRET-TOKEN",
            ])
        }
        await board.reload()

        XCTAssertEqual(board.loadFailureMessage, "Could not load settings for \(subscription.title). Try again.")
        let message = try XCTUnwrap(board.loadFailureMessage)
        XCTAssertFalse(message.contains("SECRET-TOKEN"), message)
        XCTAssertFalse(message.contains("Error Domain"), message)
        XCTAssertFalse(message.contains("NSURLErrorDomain"), message)
        XCTAssertFalse(message.contains("capacity"), message)
    }

    func testCompletionRetryMessageIsPlainAndSourceDropsAdmissionWording() throws {
        XCTAssertEqual(WiltedMacModel.completionRetryMessage,
                       "Some completions are still being finished. Wilted will retry.")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("WiltedMac/ViewModel/WiltedMacModel+EpisodeCompletion.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(source.contains("admissions"))
    }

    private struct RecognizedLine {
        let text: String
        let bounds: CGRect
        var top: CGFloat { 1 - bounds.maxY }
    }

    private func recognizedLines<V: View>(_ view: V, size: CGSize) throws -> [RecognizedLine] {
        let content = view.padding(24)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.white)
        let bitmap = try WiltedMacHeadless.render(content, size: size, scale: 2)
        return try recognizedLines(in: bitmap)
    }

    private func recognizedLines(in bitmap: NSBitmapImageRep) throws -> [RecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: try XCTUnwrap(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { RecognizedLine(text: $0.string, bounds: observation.boundingBox) }
        }.sorted { $0.top < $1.top }
    }

    private func words(in text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }
}
