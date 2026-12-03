import XCTest
@testable import WiltedMac

final class WiltedMacHeadlineTickerPlacementTests: XCTestCase {
    private typealias Motion = WiltedMacHeadlineTickerMotion

    /// Twenty stories, 600 pt apart, so one copy is 12,000 pt wide.
    private let edges: [CGFloat] = (0..<20).map { CGFloat($0) * 600 + 12 }
    private let loop: CGFloat = 12_000

    func testPerFrameStoriesAreBoundedByTheWidthNotByStoryOrCopyCount() {
        let few = Motion.visiblePlacements(
            offset: 3_000, containerWidth: 1_200, leadingEdges: Array(edges.prefix(10)),
            loopWidth: 6_000, copies: 3)
        let many = Motion.visiblePlacements(
            offset: 3_000, containerWidth: 1_200, leadingEdges: edges, loopWidth: loop, copies: 3)
        let manyCopies = Motion.visiblePlacements(
            offset: 3_000, containerWidth: 1_200, leadingEdges: edges, loopWidth: loop, copies: 40)
        XCTAssertEqual(few.count, many.count)
        XCTAssertEqual(many, manyCopies)
        XCTAssertLessThanOrEqual(many.count, 4, "a 1,200 pt window spans at most 4 stories 600 pt wide")
        let hugeCatalog = (0..<5_000).map { CGFloat($0) * 600 }
        let huge = Motion.visiblePlacements(
            offset: 600_000, containerWidth: 1_200, leadingEdges: hugeCatalog, loopWidth: 3_000_000, copies: 3)
        XCTAssertLessThanOrEqual(huge.count, 4, "a 5,000-story catalog still draws only the window")
    }

    func testVisibleStoriesCoverTheWindowWithoutGaps() {
        for offset in stride(from: CGFloat(0), to: loop, by: 137) {
            let placements = Motion.visiblePlacements(
                offset: offset, containerWidth: 1_200, leadingEdges: edges, loopWidth: loop, copies: 3)
            let xs = placements.map(\.x)
            XCTAssertEqual(xs, xs.sorted())
            let first = try? XCTUnwrap(placements.first)
            let last = try? XCTUnwrap(placements.last)
            XCTAssertLessThanOrEqual(first?.x ?? .infinity, offset + 12, "offset \(offset)")
            XCTAssertGreaterThanOrEqual((last?.x ?? 0) + 600, offset + 1_200, "offset \(offset)")
        }
    }

    func testLoopSeamShowsTheEndOfOneCopyThenTheStartOfTheNext() {
        let placements = Motion.visiblePlacements(
            offset: loop - 700, containerWidth: 1_200, leadingEdges: edges, loopWidth: loop, copies: 3)
        XCTAssertEqual(placements.map(\.copy), [0, 0, 1])
        XCTAssertEqual(placements.map(\.index), [18, 19, 0])
        XCTAssertEqual(placements[2].x, loop + edges[0])
    }

    func testNothingIsPlacedBeforeMeasurement() {
        XCTAssertTrue(Motion.visiblePlacements(
            offset: 0, containerWidth: 1_200, leadingEdges: [], loopWidth: loop, copies: 3).isEmpty)
        XCTAssertTrue(Motion.visiblePlacements(
            offset: 0, containerWidth: 1_200, leadingEdges: edges, loopWidth: 0, copies: 3).isEmpty)
    }
}
