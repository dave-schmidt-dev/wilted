import SwiftUI
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltediOS

/// A Larder row's three info lines, as on the Mac: the title on one line, "Show - duration" on the
/// second, and the publication date alone on the third.
@MainActor
final class LibraryRowInfoLinesTests: XCTestCase {
    override func setUp() async throws { await HostedAccessibility.prepare() }

    private let published = Date(timeIntervalSince1970: 1_790_942_400)
    private var dateText: String { LibraryDateFormat.day(published) }

    private func row(
        _ raw: String = "a", title: String = "A title", show: String = "The Show", duration: Double? = 600,
        kind: LibraryKind = .podcastEpisode
    ) -> LibraryRow {
        LibraryRow(
            id: try! ItemID(rawValue: raw), title: title, showTitle: show,
            durationText: duration.map(LibraryClockFormat.duration), durationSeconds: duration,
            removal: .none, publishedAt: published, removalText: nil, checkpointText: nil, kind: kind)
    }

    // MARK: the text of lines two and three

    /// Was also `testARowUnderAFeedSectionHeaderLeavesTheShowOutOfLineTwo` and `testAnUnknownShowAndAnUnknownDurationAreNamedAsSuch`.
    func testLineTwoNamesTheShowAndTheDurationAndLineThreeTheDate() {
        let cases: [(label: String, row: LibraryRow, namesShow: Bool, expected: String)] = [
            ("show and duration", row(), true, "The Show - 10:00"),
            ("under a feed section header", row(), false, "10:00"),
            ("blank show", row(show: ""), true, "Show unknown - 10:00"),
            ("whitespace-only show", row(show: " \n "), true, "Show unknown - 10:00"),
            ("unknown duration", row(duration: nil), true, "The Show - Unknown"),
            ("unknown show and duration", row(show: "", duration: nil), true, "Show unknown - Unknown"),
            ("unknown duration under a feed section header", row(duration: nil), false, "Unknown"),
            ("padded show, padding is trimmed", row(show: "  Padded  "), true, "Padded - 10:00")
        ]
        for (label, episode, namesShow, expected) in cases {
            XCTAssertEqual(episode.showAndDurationText(namesShow: namesShow), expected, label)
        }
        XCTAssertEqual(row().publicationDateText, dateText)
        XCTAssertTrue(dateText.range(of: #"^[A-Z][a-z]{2} \d{1,2}, \d{4}$"#, options: .regularExpression) != nil, dateText)
    }

    func testTheOneLineDetailOtherCallersUseIsUnchanged() {
        XCTAssertEqual(row().detailText(), "The Show - 10:00 - \(dateText)")
        XCTAssertEqual(row().detailText(namesShow: false), "10:00 - \(dateText)")
        XCTAssertEqual(row(show: "", duration: nil).detailText(), "Show unknown - Unknown - \(dateText)")
    }

    // MARK: what the row paints and VoiceOver reads

    private func hosted(_ episode: LibraryRow, namesShow: Bool = true, width: CGFloat = 390) -> HostedView<some View> {
        HostedView(
            LibraryRowView(row: episode, media: .onPhone, onPlay: {}, deviceKind: "iPhone", showsShowName: namesShow).padding(16),
            size: CGSize(width: width, height: 400))
    }

    /// Was also the feed-section, unknown show and duration, and report row tests, which differed only in the row.
    func testTheRowCarriesTheShowAndDurationLineAndTheDateLineAsTwoElements() throws {
        let cases: [(label: String, row: LibraryRow, namesShow: Bool, expected: String)] = [
            ("show and duration", row(), true, "The Show - 10:00"),
            ("feed section row drops the show", row(), false, "10:00"),
            ("unknown show and duration", row(show: "", duration: nil), true, "Show unknown - Unknown"),
            ("report keeps its icon and the same two lines", row(kind: .report), true, "The Show - 10:00")
        ]
        for (label, episode, namesShow, expected) in cases {
            let view = hosted(episode, namesShow: namesShow)
            let meta = try XCTUnwrap(view.element("wilted-library-meta-a"), label)
            let date = try XCTUnwrap(view.element("wilted-library-date-a"), label)
            XCTAssertEqual(meta.label, expected, label)
            XCTAssertEqual(date.label, dateText, label)
            if label == "show and duration" {
                let spoken = [meta.label, date.label].compactMap { $0 }.joined(separator: " ")
                for part in ["The Show", "10:00", dateText] {
                    XCTAssertEqual(spoken.components(separatedBy: part).count - 1, 1, "\(label): \(part) is read exactly once: \(spoken)")
                }
            }
        }
    }

    func testTheDateSitsOnItsOwnLineBelowTheShowAndDuration() throws {
        let view = hosted(row())
        let title = try XCTUnwrap(view.element("wilted-library-title-a"))
        let meta = try XCTUnwrap(view.element("wilted-library-meta-a"))
        let date = try XCTUnwrap(view.element("wilted-library-date-a"))
        XCTAssertLessThanOrEqual(title.frame.maxY, meta.frame.minY + 1, "title, then show and duration")
        XCTAssertLessThanOrEqual(meta.frame.maxY, date.frame.minY + 1, "the date is below, not beside")
        XCTAssertEqual(date.frame.minX, meta.frame.minX, accuracy: 1, "both lines start at the same edge")
    }

    func testALongTitleStaysOnOneLine() throws {
        let short = hosted(row(title: "Short"))
        let long = hosted(row(title: String(repeating: "A much longer title than one line holds ", count: 6)))
        let shortTitle = try XCTUnwrap(short.element("wilted-library-title-a"))
        let longTitle = try XCTUnwrap(long.element("wilted-library-title-a"))
        XCTAssertEqual(longTitle.frame.height, shortTitle.frame.height, accuracy: 0.5, "one line, cut with an ellipsis")
    }

    func testALongShowYieldsToTheWholeDurationAndDateAtPhoneWidths() throws {
        let longShow = "An exceptionally long program name that keeps going across the entire metadata line"
        for width: CGFloat in [320, 390] {
            let capture = try PhoneLayoutCapture(
                LibraryRowView(row: row(show: longShow), media: .onPhone, onPlay: {}, deviceKind: "iPhone"), width: width, scheme: .light)
            let dateLine = try XCTUnwrap(capture.paintedLine(containing: dateText), "the date is whole: \(capture.text)")
            let durationLine = try XCTUnwrap(capture.paintedLine(containing: "10:00"), "the duration is whole: \(capture.text)")
            XCTAssertLessThan(dateLine.box.midY, durationLine.box.midY, "the date is under the show and duration at \(width)")
            XCTAssertFalse(dateLine.text.contains("10:00"), "the date has a line to itself: \(dateLine.text)")
            XCTAssertFalse(durationLine.text.contains(dateText), "the duration's line holds no date: \(durationLine.text)")
        }
    }

    /// On an iPad the checkpoint line names the iPad, never "this iPhone".
    func testCheckpointLineOnAnIPadNamesTheIPad() {
        XCTAssertEqual(LibraryCheckpointLine.localText(isPlaying: true, position: 252, deviceKind: "iPad"),
                       "Playing on this iPad at 04:12")
        XCTAssertEqual(LibraryCheckpointLine.localText(isPlaying: false, position: 3_725, deviceKind: "iPad"),
                       "Paused on this iPad at 1:02:05")
    }
}
