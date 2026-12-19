import AppKit
import SwiftUI
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

extension WiltedPixelSnapshotTests {
    func testShowSettingsPagePixelBaselines() throws {
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/show-settings.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL).rawValue
        let subscription = WiltedMacSubscription(
            id: feedID, title: "Show Settings Example", feedURL: feedURL, episodeCount: 0,
            subscribedAt: Date(timeIntervalSince1970: 1_700_000_000), enabled: true
        )
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory("show-settings-pixel"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.subscriptions = [subscription]
        let board = WiltedMacFeedPolicyBoard(model: model)
        board.loadForPreview(feedID: feedID, isArticleFeed: false, isNews: false)

        let unchanged = showSettingsImage(model: model, board: board, subscription: subscription, appearance: .light)
        assertSnapshot(
            unchanged,
            named: WiltedSnapshotContract.shellName(kind: "show-settings", appearance: .light),
            testName: "testShowSettingsPagePixelBaselines"
        )

        board.loadForPreview(feedID: feedID, policy: FeedAutomationPolicy(autoKeep: .on),
                             isArticleFeed: false, isNews: false)
        let changed = showSettingsImage(model: model, board: board, subscription: subscription, appearance: .light)
        assertSnapshot(
            changed,
            named: WiltedSnapshotContract.shellName(kind: "show-settings-changed", appearance: .light),
            testName: "testShowSettingsPagePixelBaselines"
        )
    }

    func testArticleShowSettingsPixelBaselines() throws {
        let feedURL = try XCTUnwrap(URL(string: "https://blog.example.test/feed.xml"))
        let feedID = try ItemID.articleFeed(canonicalFeedURL: feedURL).rawValue
        let subscription = WiltedMacSubscription(
            id: feedID, title: "The Example Blog", feedURL: feedURL, episodeCount: 0,
            subscribedAt: Date(timeIntervalSince1970: 1_700_000_000), enabled: true
        )
        for appearance in WiltedAppearance.allCases {
            let model = WiltedMacModel(
                arguments: [],
                stateDirectoryOverride: wiltedTemporaryDirectory("show-settings-article-pixel"),
                preferences: WiltedMacTestPreferences.ephemeral()
            )
            addTeardownBlock { await model.close() }
            model.subscriptions = [subscription]
            let board = WiltedMacFeedPolicyBoard(model: model)
            board.loadForPreview(feedID: feedID, isArticleFeed: true, isNews: true)
            let image = showSettingsImage(
                model: model, board: board, subscription: subscription, appearance: appearance
            )
            let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            XCTAssertGreaterThan(distinctColorCount(in: bitmap), 8, "the article Show settings page drew")
            assertSnapshot(
                image,
                named: WiltedSnapshotContract.shellName(kind: "show-settings-article", appearance: appearance),
                testName: "testArticleShowSettingsPixelBaselines"
            )
        }
    }

    private func showSettingsImage(
        model: WiltedMacModel,
        board: WiltedMacFeedPolicyBoard,
        subscription: WiltedMacSubscription,
        appearance: WiltedAppearance
    ) -> NSImage {
        let content = WiltedMacShowSettingsView(model: model, board: board, subscription: subscription)
            .environment(\.wiltedTextScale, model.textScale)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(WiltedTheme.color(.page, scheme: appearance == .dark ? .dark : .light))
        return render(
            content,
            variant: .init(appearance: appearance, dynamicType: .standard, reduceMotion: false),
            size: windowCanvas
        )
    }
}

extension WiltedPixelSnapshotTests {
    /// The Recent windows list under the Off-peak controls, drawn from
    /// synthetic records: the newest window expanded so its failed episode's
    /// reason is visible, and the second-newest window still open.
    ///
    /// No committed bitmap baseline exists for this surface yet; like the
    /// full-window player, this capture is content-verified rather than
    /// pixel-compared until the attended visual review records one.
    func testRecentWindowsPixelEvidenceShowsFailureReasonAndInProgressWindow() throws {
        let records = WiltedRecentWindowsPixelFixture.records
        let rows = WiltedRecentWindowsPresentation.rows(from: records)
        XCTAssertEqual(rows.count, WiltedRecentWindowsPresentation.maximumRows, "the newest seven windows render")

        func listContent(scheme: ColorScheme) -> some View {
            WiltedSettingsCard(title: "Processing") {
                WiltedRecentWindowsView(
                    controller: WiltedRecentWindowsController(records: records),
                    expandedWindowIDs: .constant([rows[0].id])
                )
            }
            .padding(WiltedTheme.Spacing.large)
            .environment(\.wiltedTextScale, .standard)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(WiltedTheme.color(.page, scheme: scheme))
        }

        // What the snapshot shows, read back from its pixels: the failed
        // episode's reason and the still-open window.
        let text = try WiltedMacHeadless.recognizedText(
            listContent(scheme: .light), size: CGSize(width: 520, height: 720)
        ).joined(separator: " ")
        let folded = text.replacingOccurrences(of: " ", with: "").lowercased()
        XCTAssertTrue(folded.contains("recentwindows"), "the list heading drew: \(text)")
        XCTAssertTrue(folded.contains("workertimedout"), "the failed episode's reason drew: \(text)")
        XCTAssertTrue(folded.contains("inprogress"), "the still-open window drew: \(text)")
        XCTAssertEqual(
            folded.components(separatedBy: "cloud").count - 1, 7,
            "exactly the newest seven windows render, not nine: \(text)"
        )

        for appearance in WiltedAppearance.allCases {
            let image = render(
                listContent(scheme: appearance == .dark ? .dark : .light),
                variant: .init(appearance: appearance, dynamicType: .standard, reduceMotion: false),
                size: CGSize(width: 520, height: 720)
            )
            let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            XCTAssertGreaterThan(
                distinctColorCount(in: bitmap), 8,
                "the Recent windows list drew in \(appearance.rawValue)"
            )
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "recent-windows-\(appearance.rawValue)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

/// Synthetic window records for the Recent windows pixel capture: nine
/// stored openings, the newest with a failed episode and a settled cloud
/// cost, the second-newest still open, so the seven-row limit and both
/// states are visible in one render.
private enum WiltedRecentWindowsPixelFixture {
    private static let base = Date(timeIntervalSince1970: 1_800_000_000)

    static var records: [WiltedWindowRecord] {
        let prepared = (0..<4).map { (index: Int) -> WiltedWindowRecord.Episode in
            WiltedWindowRecord.Episode(
                itemID: "prepared-\(index)", title: "Prepared episode \(index)",
                startedAt: base.addingTimeInterval(TimeInterval(60 * (index + 1))),
                finishedAt: base.addingTimeInterval(TimeInterval(60 * (index + 2))),
                outcome: .prepared
            )
        }
        let failed = WiltedWindowRecord.Episode(
            itemID: "failed-episode", title: "Failed episode",
            startedAt: base.addingTimeInterval(300), finishedAt: base.addingTimeInterval(900),
            outcome: .failed, failureReason: "workerTimedOut", estimatedUSD: 0.02
        )
        var records: [WiltedWindowRecord] = [
            window(index: 8, closedAfter: 3_600, episodes: prepared + [failed]),
            window(index: 7, closedAfter: nil, episodes: [
                .init(itemID: "in-flight", title: "In-flight episode", outcome: .prepared)
            ])
        ]
        for index in 0..<7 {
            records.append(window(index: index, closedAfter: 1_200, episodes: [
                .init(itemID: "episode-\(index)", title: "Window \(index) episode", outcome: .prepared)
            ]))
        }
        return records
    }

    private static func window(
        index: Int,
        closedAfter close: TimeInterval?,
        episodes: [WiltedWindowRecord.Episode]
    ) -> WiltedWindowRecord {
        let opening = base.addingTimeInterval(TimeInterval(index) * 86_400)
        return WiltedWindowRecord(
            opening: opening,
            closedAt: close.map { opening.addingTimeInterval($0) },
            transcriptionMode: .cloud,
            episodes: episodes
        )
    }
}
