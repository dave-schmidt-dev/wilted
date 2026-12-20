import SwiftUI
import XCTest
@testable import WiltedMac

/// The Recent windows list in Settings → Listening → Preparing: the last
/// seven Off-peak openings from the durable window ledger, their counts,
/// duration, cost, and each episode's outcome and failure reason.
@MainActor
final class WiltedRecentWindowsViewTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(
        index: Int,
        mode: WiltedWindowRecord.TranscriptionMode = .local,
        closedAfter close: TimeInterval? = 600,
        episodes: [WiltedWindowRecord.Episode] = []
    ) -> WiltedWindowRecord {
        let opening = base.addingTimeInterval(TimeInterval(index) * 86_400)
        return WiltedWindowRecord(
            opening: opening,
            closedAt: close.map { opening.addingTimeInterval($0) },
            transcriptionMode: mode,
            episodes: episodes
        )
    }

    // MARK: Presentation

    func testKnownReasonCodesShowPlainWordsAndUnknownCodesShowAsRecorded() {
        XCTAssertEqual(WiltedRecentWindowsPresentation.reasonLabel("not-admitted"), "Not accepted for this window")
        XCTAssertEqual(WiltedRecentWindowsPresentation.reasonLabel("closing"), "Wilted was quitting")
        XCTAssertEqual(WiltedRecentWindowsPresentation.reasonLabel("held"), "Held in the queue")
        XCTAssertEqual(WiltedRecentWindowsPresentation.reasonLabel("withdrawn"), "Removed from the queue")
        XCTAssertEqual(WiltedRecentWindowsPresentation.reasonLabel("yielded"), "Paused while Wilted was open")
        XCTAssertEqual(
            WiltedRecentWindowsPresentation.reasonLabel("workerTimedOut"),
            "Worker timed out",
            "the known worker timeout shows plain, properly spaced words"
        )
        XCTAssertEqual(
            WiltedRecentWindowsPresentation.reasonLabel("workerFailed:odd"),
            "workerFailed:odd",
            "an unknown code is shown exactly as recorded"
        )
    }

    func testNineStoredWindowsPresentAsExactlyTheNewestSeven() {
        let records = (0..<9).map { window(index: $0, mode: .cloud) }
        // The ledger returns newest first; the presentation must not depend on it.
        let rows = WiltedRecentWindowsPresentation.rows(from: Array(records.reversed()))
        XCTAssertEqual(WiltedRecentWindowsPresentation.maximumRows, 7)
        XCTAssertEqual(rows.count, 7, "only the newest seven windows render")
        XCTAssertEqual(
            rows.map(\.opening),
            [8, 7, 6, 5, 4, 3, 2].map { base.addingTimeInterval(TimeInterval($0) * 86_400) },
            "the rows are the newest seven openings, newest first"
        )
        XCTAssertTrue(rows.allSatisfy { $0.modeLabel == "Cloud" })
    }

    func testTwoRecordsForOneOpeningPresentAsOneRow() {
        let records = [
            window(index: 0, closedAfter: 600),
            WiltedWindowRecord(opening: base.addingTimeInterval(0.0005), closedAt: nil, episodes: [])
        ]
        let rows = WiltedRecentWindowsPresentation.rows(from: records)
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].isInProgress, "the newest record for one opening wins")
    }

    func testRowsSummarizeCountsDurationModeAndCloudCost() {
        let opening = base
        let episodes: [WiltedWindowRecord.Episode] = [
            .init(itemID: "a", title: "Prepared one", outcome: .prepared),
            .init(itemID: "b", title: "Prepared two", outcome: .prepared, estimatedUSD: 0.02),
            .init(itemID: "c", title: "Prepared three", outcome: .prepared),
            .init(itemID: "d", title: "Prepared four", outcome: .prepared),
            .init(itemID: "e", title: "Failed one", outcome: .failed,
                  failureReason: "workerTimedOut", estimatedUSD: 0.02),
            .init(itemID: "f", title: "Skipped one", outcome: .skipped, failureReason: "held"),
            .init(itemID: "g", title: "Skipped two", outcome: .skipped)
        ]
        let record = WiltedWindowRecord(
            opening: opening,
            closedAt: opening.addingTimeInterval(4_320),
            transcriptionMode: .cloud,
            episodes: episodes
        )
        let row = WiltedRecentWindowsPresentation.row(record)
        XCTAssertEqual(row.outcomeSummary, "4 prepared · 1 failed · 2 skipped")
        XCTAssertEqual(row.durationTitle, "1 hr 12 min")
        XCTAssertEqual(row.costTitle, "$0.04")
        XCTAssertEqual(row.modeLabel, "Cloud")
        XCTAssertFalse(row.isInProgress)
        XCTAssertEqual(row.detailTitle, "4 prepared · 1 failed · 2 skipped · 1 hr 12 min · $0.04")
    }

    func testWindowShowsDisplayModeAndEachStartedEpisodeShowsItsLocation() {
        let episodes: [WiltedWindowRecord.Episode] = [
            .init(itemID: "a", title: "Ran local", startedAt: base, outcome: .prepared, location: .local),
            .init(itemID: "b", title: "Ran cloud", startedAt: base, outcome: .prepared, location: .cloud),
            .init(itemID: "c", title: "Never started", outcome: .skipped, failureReason: "held")
        ]
        // The stored mode says Local, but the started episodes differ: Mixed.
        let mixed = WiltedRecentWindowsPresentation.row(window(index: 0, mode: .local, episodes: episodes))
        XCTAssertEqual(mixed.modeLabel, "Mixed")
        XCTAssertEqual(mixed.episodes.map(\.locationLabel), ["Local", "Cloud", nil])
        XCTAssertTrue(mixed.spokenSummary.contains("Mixed"))

        // Started episodes decide the mode over the stored one; with none started the stored mode shows.
        let cloud = WiltedRecentWindowsPresentation.row(window(index: 1, mode: .local, episodes: [episodes[1]]))
        XCTAssertEqual(cloud.modeLabel, "Cloud")
        let notStarted = WiltedRecentWindowsPresentation.row(window(index: 2, mode: .cloud, episodes: [episodes[2]]))
        XCTAssertEqual(notStarted.modeLabel, "Cloud")
    }

    func testMixedWindowDisclosureDrawsEachEpisodesLocation() throws {
        let record = window(index: 0, mode: .local, episodes: [
            .init(itemID: "a", title: "Alpha episode", startedAt: base, outcome: .prepared, location: .local),
            .init(itemID: "b", title: "Bravo episode", startedAt: base, outcome: .prepared, location: .cloud)
        ])
        let row = WiltedRecentWindowsPresentation.row(record)
        let view = WiltedSettingsCard(title: "Processing") {
            WiltedRecentWindowsView(
                controller: WiltedRecentWindowsController(records: [record]),
                expandedWindowIDs: .constant([row.id])
            )
        }
        .padding(WiltedTheme.Spacing.large)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        let text = try WiltedMacHeadless.recognizedText(view, size: CGSize(width: 520, height: 360))
            .joined(separator: " ")
        let folded = text.replacingOccurrences(of: " ", with: "").lowercased()
        XCTAssertTrue(folded.contains("mixed"), "the window row says Mixed: \(text)")
        XCTAssertTrue(folded.contains("prepared·local") || folded.contains("prepared-local")
                      || (folded.contains("local") && folded.contains("alphaepisode")), text)
        XCTAssertTrue(folded.contains("cloud"), "the cloud episode's location drew: \(text)")
    }

    func testDurationTitlesReadAsPlainWords() {
        func title(_ seconds: TimeInterval) -> String {
            WiltedRecentWindowsPresentation.durationTitle(
                from: base, to: base.addingTimeInterval(seconds)
            )
        }
        XCTAssertEqual(title(0), "under a minute")
        XCTAssertEqual(title(59), "under a minute")
        XCTAssertEqual(title(60), "1 min")
        XCTAssertEqual(title(720), "12 min")
        XCTAssertEqual(title(3_600), "1 hr")
        XCTAssertEqual(title(4_320), "1 hr 12 min")
    }

    func testAnOpenWindowReadsAsInProgressAndAnEmptyWindowNamesNoEpisodes() {
        let open = WiltedRecentWindowsPresentation.row(WiltedWindowRecord(
            opening: base,
            closedAt: nil,
            episodes: [.init(itemID: "a", title: "Prepared one", outcome: .prepared)]
        ))
        XCTAssertTrue(open.isInProgress)
        XCTAssertNil(open.durationTitle)
        XCTAssertEqual(open.detailTitle, "1 prepared · 0 failed · In progress")

        let empty = WiltedRecentWindowsPresentation.row(WiltedWindowRecord(opening: base))
        XCTAssertEqual(empty.outcomeSummary, "No episodes")
        XCTAssertTrue(empty.episodes.isEmpty)
    }

    func testEpisodeRowsCarryOutcomeTimeAndFailureReason() throws {
        let failed = WiltedWindowRecord.Episode(
            itemID: "failed-episode", title: "Failed episode",
            startedAt: base.addingTimeInterval(300), finishedAt: base.addingTimeInterval(900),
            outcome: .failed, failureReason: "workerTimedOut", transcriptionSeconds: 90
        )
        let prepared = WiltedWindowRecord.Episode(
            itemID: "prepared-episode", title: "Prepared episode", outcome: .prepared
        )
        let row = WiltedRecentWindowsPresentation.row(WiltedWindowRecord(
            opening: base, closedAt: base.addingTimeInterval(1_000), episodes: [failed, prepared]
        ))
        XCTAssertEqual(row.episodes.count, 2)

        let failedRow = try XCTUnwrap(row.episodes.first { $0.id.contains("failed-episode") })
        XCTAssertEqual(failedRow.title, "Failed episode")
        XCTAssertEqual(failedRow.outcomeLabel, "Failed")
        XCTAssertTrue(failedRow.isFailure)
        XCTAssertEqual(failedRow.failureReason, "Worker timed out")
        XCTAssertNotNil(failedRow.timeLabel)

        let preparedRow = try XCTUnwrap(row.episodes.first { $0.id.contains("prepared-episode") })
        XCTAssertEqual(preparedRow.outcomeLabel, "Prepared")
        XCTAssertFalse(preparedRow.isFailure)
        XCTAssertNil(preparedRow.failureReason)
        XCTAssertNil(preparedRow.timeLabel)
    }

    // MARK: Controller

    func testControllerLoadsTheSevenNewestWindowsFromTheStoredLedger() async throws {
        let directory = wiltedTemporaryDirectory("recent-windows-controller")
        let ledger = WiltedWindowLedger(directory: directory)
        for index in 0..<9 {
            let opening = base.addingTimeInterval(TimeInterval(index) * 86_400)
            _ = try ledger.open(opening: opening, now: opening, transcriptionMode: .cloud)
            _ = try ledger.recordEpisode(
                opening: opening,
                episode: .init(
                    itemID: "episode-\(index)", title: "Episode \(index)",
                    startedAt: opening, finishedAt: opening.addingTimeInterval(600),
                    outcome: .prepared, transcriptionSeconds: 600
                ),
                now: opening.addingTimeInterval(600)
            )
            _ = try ledger.close(opening: opening, at: opening.addingTimeInterval(600))
        }

        let controller = WiltedRecentWindowsController(directory: directory)
        await controller.refresh()

        XCTAssertFalse(controller.isUnavailable)
        XCTAssertNil(controller.unavailableMessage)
        XCTAssertEqual(controller.rows.count, 7)
        XCTAssertEqual(controller.rows.first?.opening, base.addingTimeInterval(8 * 86_400))
        XCTAssertEqual(controller.rows.last?.opening, base.addingTimeInterval(2 * 86_400))
        XCTAssertEqual(controller.rows.first?.outcomeSummary, "1 prepared · 0 failed")
    }

    func testMissingLedgerReadsAsAnEmptyHistory() async {
        let controller = WiltedRecentWindowsController(
            directory: wiltedTemporaryDirectory("recent-windows-missing")
        )
        await controller.refresh()
        XCTAssertFalse(controller.isUnavailable)
        XCTAssertTrue(controller.rows.isEmpty)
    }

    func testUnreadableLedgerShowsPlainRecoveryCopyWithoutRawErrors() async throws {
        let directory = wiltedTemporaryDirectory("recent-windows-corrupt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not a window ledger".utf8)
            .write(to: directory.appendingPathComponent(WiltedWindowLedger.fileName))

        let controller = WiltedRecentWindowsController(directory: directory)
        await controller.refresh()

        XCTAssertTrue(controller.isUnavailable)
        XCTAssertTrue(controller.rows.isEmpty)
        let message = try XCTUnwrap(controller.unavailableMessage)
        XCTAssertTrue(message.contains("could not be read"), message)
        XCTAssertTrue(message.contains("left untouched"), message)
        XCTAssertFalse(message.contains("not a window ledger"), "no raw file bytes reach the reader")
    }

    func testSeededControllerPresentsSuppliedRecordsWithoutReadingStorage() async {
        let records = [window(index: 0, mode: .cloud)]
        let controller = WiltedRecentWindowsController(records: records)
        XCTAssertEqual(controller.rows.count, 1)
        XCTAssertEqual(controller.rows.first?.modeLabel, "Cloud")

        await controller.refresh()

        XCTAssertEqual(controller.rows.count, 1, "a seeded controller keeps its supplied rows")
        XCTAssertFalse(controller.isUnavailable)
    }

    // MARK: Rendering

    /// Nine stored windows, the newest carrying a failed episode whose reason
    /// the disclosure shows, the second-newest still open.
    private func renderRecords() -> [WiltedWindowRecord] {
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
            outcome: .failed, failureReason: "workerTimedOut"
        )
        var records: [WiltedWindowRecord] = [
            window(index: 0, mode: .cloud, closedAfter: 600, episodes: [
                .init(itemID: "old-episode", title: "Too old to show", outcome: .prepared)
            ]),
            window(index: 1, mode: .cloud, closedAfter: 600, episodes: [
                .init(itemID: "older-episode", title: "Also too old to show", outcome: .prepared)
            ]),
            window(index: 7, mode: .cloud, closedAfter: nil, episodes: [
                .init(itemID: "in-flight", title: "In-flight episode", outcome: .prepared)
            ]),
            window(index: 8, mode: .cloud, closedAfter: 3_600, episodes: prepared + [failed])
        ]
        for index in 2..<7 {
            records.append(window(index: index, mode: .cloud, closedAfter: 1_200, episodes: [
                .init(itemID: "episode-\(index)", title: "Window \(index) episode", outcome: .prepared)
            ]))
        }
        return records
    }

    func testRenderedListShowsNewestWindowsFailureReasonAndInProgressState() throws {
        let records = renderRecords()
        let rows = WiltedRecentWindowsPresentation.rows(from: records)
        XCTAssertEqual(rows.count, 7)

        let view = WiltedRecentWindowsView(
            controller: WiltedRecentWindowsController(records: records),
            expandedWindowIDs: .constant([rows[0].id])
        )
        .padding(WiltedTheme.Spacing.medium)
        .frame(width: 520, height: 700, alignment: .topLeading)
        .background(WiltedTheme.color(.page, scheme: .light))

        let text = try WiltedMacHeadless.recognizedText(view, size: CGSize(width: 568, height: 748))
            .joined(separator: " ")
        let folded = text.replacingOccurrences(of: " ", with: "").lowercased()

        XCTAssertTrue(folded.contains("recentwindows"), "the list heading drew: \(text)")
        XCTAssertTrue(folded.contains("4prepared"), "the counts drew: \(text)")
        XCTAssertTrue(folded.contains("1failed"), "the counts drew: \(text)")
        XCTAssertTrue(folded.contains("workertimedout"), "the expanded failure reason drew: \(text)")
        XCTAssertTrue(folded.contains("inprogress"), "the still-open window drew: \(text)")
        XCTAssertEqual(
            folded.components(separatedBy: "cloud").count - 1, 7,
            "exactly the newest seven windows render, not nine: \(text)"
        )
    }

    func testRenderedEmptyStateNamesTheListPlainly() throws {
        let view = WiltedRecentWindowsView(
            controller: WiltedRecentWindowsController(records: [])
        )
        .padding(WiltedTheme.Spacing.medium)
        .frame(width: 520, height: 200, alignment: .topLeading)
        .background(WiltedTheme.color(.page, scheme: .light))

        let text = try WiltedMacHeadless.recognizedText(view, size: CGSize(width: 568, height: 248))
            .joined(separator: " ")
        let folded = text.replacingOccurrences(of: " ", with: "").lowercased()
        XCTAssertTrue(folded.contains("recentwindows"), "the list heading drew: \(text)")
        XCTAssertTrue(folded.contains("nooff-peakwindowsyet"), "the empty state drew: \(text)")
    }
}
