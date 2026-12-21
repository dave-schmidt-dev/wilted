import CoreGraphics
import XCTest

/// Turns Vision text boxes into reading lines for the player-bar OCR checks.
///
/// Vision sometimes splits the readout `1:00 of 30:00` into two boxes. Their edges can touch, leave a
/// small gap, or overlap by a point or two, depending on the rest of the image (on 2026-12-21 the
/// fixture's release date alone moved the split to a 2pt overlap). A box ending in " of" is joined
/// with the nearest box to its right on the same baseline whose left edge is within one text height
/// of its right edge, in either direction. Boxes on another line or further away stay separate, so a
/// readout that really wrapped or was pushed apart still fails.
enum WiltedMacPlayerOCRLines {
    /// - Parameters:
    ///   - boxes: Vision results in normalized image coordinates (origin bottom-left).
    ///   - size: the rendered size in points, used to compare distances in points.
    /// - Returns: lines with their top edge as a fraction of the height from the top, sorted top-down.
    static func lines(
        _ boxes: [(text: String, rect: CGRect)], size: CGSize
    ) -> [(text: String, top: CGFloat)] {
        boxes.map { left in
            guard left.text.hasSuffix(" of") else { return (left.text, 1 - left.rect.maxY) }
            let height = left.rect.height * size.height
            let neighbor = boxes.filter {
                guard $0.rect != left.rect else { return false }
                let gap = ($0.rect.minX - left.rect.maxX) * size.width
                return abs(gap) < height && $0.rect.midX > left.rect.maxX
                    && abs($0.rect.midY - left.rect.midY) * size.height < height / 3
            }.min { $0.rect.minX < $1.rect.minX }
            let text = left.text + (neighbor.map { " " + $0.text } ?? "")
            return (text, 1 - left.rect.maxY)
        }.sorted { $0.1 < $1.1 }
    }
}

final class WiltedMacPlayerOCRLinesTests: XCTestCase {
    private let size = CGSize(width: 500, height: 260)

    /// A box in points (origin top-left), converted to Vision's normalized bottom-left rect.
    private func box(_ text: String, x: CGFloat, to maxX: CGFloat, y: CGFloat = 107, h: CGFloat = 17)
        -> (text: String, rect: CGRect) {
        (text, CGRect(x: x / size.width, y: (size.height - y - h / 2) / size.height,
                      width: (maxX - x) / size.width, height: h / size.height))
    }

    private func texts(_ boxes: [(text: String, rect: CGRect)]) -> [String] {
        WiltedMacPlayerOCRLines.lines(boxes, size: size).map(\.text)
    }

    /// The 2026-12-21 failure: the two halves overlap by 2pt on one baseline.
    func testOverlappingHalvesOfTheReadoutAreJoined() {
        let lines = texts([box("1:00 of", x: 297, to: 381), box("30:00", x: 379, to: 451)])
        XCTAssertTrue(lines.contains("1:00 of 30:00"), "\(lines)")
    }

    func testHalvesWithASmallGapAreJoined() {
        let lines = texts([box("1:00 of", x: 297, to: 378), box("30:00", x: 384, to: 456)])
        XCTAssertTrue(lines.contains("1:00 of 30:00"), "\(lines)")
    }

    func testAWrappedReadoutIsNotJoined() {
        let lines = texts([box("1:00 of", x: 297, to: 381), box("30:00", x: 297, to: 369, y: 130)])
        XCTAssertFalse(lines.contains { $0.contains("of 30:00") }, "\(lines)")
    }

    func testAFarAwayTotalIsNotJoined() {
        let lines = texts([box("1:00 of", x: 100, to: 184), box("30:00", x: 300, to: 372)])
        XCTAssertFalse(lines.contains { $0.contains("of 30:00") }, "\(lines)")
    }

    func testATotalLeftOfTheElapsedTimeIsNotJoined() {
        let lines = texts([box("1:00 of", x: 297, to: 381), box("30:00", x: 220, to: 292)])
        XCTAssertFalse(lines.contains { $0.contains("of 30:00") }, "\(lines)")
    }
}
