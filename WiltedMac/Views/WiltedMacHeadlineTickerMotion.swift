import SwiftUI
import WiltedLibrary

enum WiltedMacHeadlineTickerMotion {
    /// Steady crawl speed in points per second.
    static let steadySpeed: CGFloat = 36

    static let separator = "•"

    static func shouldAutoScroll(
        reduceMotion: Bool,
        isHovering: Bool,
        hasKeyboardFocus: Bool,
        isPresentingStory: Bool,
        storyCount: Int
    ) -> Bool {
        storyCount > 0 && !reduceMotion && !isHovering && !hasKeyboardFocus && !isPresentingStory
    }

    static func wrapOffset(_ offset: CGFloat, loopWidth: CGFloat) -> CGFloat {
        guard loopWidth > 0 else { return 0 }
        let remainder = offset.truncatingRemainder(dividingBy: loopWidth)
        return remainder >= 0 ? remainder : remainder + loopWidth
    }

    static func copiesNeeded(containerWidth: CGFloat, loopWidth: CGFloat) -> Int {
        guard containerWidth > 0, loopWidth > 0 else { return 2 }
        return max(2, Int(ceil((containerWidth + loopWidth) / loopWidth)) + 1)
    }

    static func estimatedSequenceWidth(for stories: [LibraryHeadlineStory]) -> CGFloat {
        let characters = stories.reduce(0) { $0 + $1.publisherName.count + $1.title.count }
        return max(CGFloat(characters) * 8 + CGFloat(stories.count) * 48, 320)
    }

    /// One story drawn by the moving layer: which copy and story, and where its leading edge sits
    /// along the whole track.
    struct Placement: Equatable, Identifiable {
        let copy: Int
        let index: Int
        let x: CGFloat
        var id: Int { copy * 100_000 + index }
    }

    /// The stories whose span overlaps the window the container shows at `offset`. Each frame
    /// draws only these, so per-frame work depends on the container width, not on the story or
    /// copy count. `leadingEdges` holds each story's leading edge within one copy, in order.
    static func visiblePlacements(
        offset: CGFloat, containerWidth: CGFloat, leadingEdges: [CGFloat], loopWidth: CGFloat, copies: Int
    ) -> [Placement] {
        guard loopWidth > 0, !leadingEdges.isEmpty, copies > 0 else { return [] }
        let lower = offset - 1
        let upper = offset + containerWidth + 1
        let firstCopy = max(0, Int(floor(lower / loopWidth)))
        let lastCopy = min(copies - 1, Int(floor(upper / loopWidth)))
        guard firstCopy <= lastCopy else { return [] }
        var placements: [Placement] = []
        for copy in firstCopy...lastCopy {
            let base = CGFloat(copy) * loopWidth
            for index in leadingEdges.indices {
                let start = base + leadingEdges[index]
                let end = base + (index + 1 < leadingEdges.count ? leadingEdges[index + 1] : loopWidth)
                if end > lower && start < upper {
                    placements.append(Placement(copy: copy, index: index, x: start))
                }
            }
        }
        return placements
    }

    static func focusedStoryOffset(leadingEdge: CGFloat, leftInset: CGFloat, loopWidth: CGFloat) -> CGFloat {
        min(max(0, leadingEdge - leftInset), max(0, loopWidth - 1))
    }
}

struct WiltedMacHeadlineTickerMotionState {
    private(set) var accumulatedOffset: CGFloat = 0
    private var resumeDate: Date?

    mutating func resume(at date: Date) {
        resumeDate = date
    }

    mutating func pause(at date: Date, loopWidth: CGFloat) {
        if let resumeDate {
            let elapsed = max(0, date.timeIntervalSince(resumeDate))
            accumulatedOffset = WiltedMacHeadlineTickerMotion.wrapOffset(
                accumulatedOffset + CGFloat(elapsed) * WiltedMacHeadlineTickerMotion.steadySpeed,
                loopWidth: loopWidth
            )
        }
        resumeDate = nil
    }

    mutating func revealFocusedStory(at offset: CGFloat, loopWidth: CGFloat) {
        resumeDate = nil
        accumulatedOffset = WiltedMacHeadlineTickerMotion.wrapOffset(offset, loopWidth: loopWidth)
    }

    func offset(at date: Date, loopWidth: CGFloat) -> CGFloat {
        guard let resumeDate else { return accumulatedOffset }
        let elapsed = max(0, date.timeIntervalSince(resumeDate))
        return WiltedMacHeadlineTickerMotion.wrapOffset(
            accumulatedOffset + CGFloat(elapsed) * WiltedMacHeadlineTickerMotion.steadySpeed,
            loopWidth: loopWidth
        )
    }
}

struct WiltedMacHeadlineTickerSequencePin {
    private(set) var snapshot: [LibraryHeadlineStory]?

    func stories(current: [LibraryHeadlineStory]) -> [LibraryHeadlineStory] {
        snapshot ?? Array(current.prefix(20))
    }

    mutating func pin(_ stories: [LibraryHeadlineStory]) {
        guard snapshot == nil else { return }
        snapshot = Array(stories.prefix(20))
    }

    mutating func release() {
        snapshot = nil
    }
}

enum WiltedMacHeadlineTickerSelection {
    static func currentStory(
        matching snapshot: LibraryHeadlineStory,
        in projection: LibraryHeadlineProjection?
    ) -> LibraryHeadlineStory {
        projection?.saved.first(where: { $0.id == snapshot.id })
            ?? projection?.recent.first(where: { $0.id == snapshot.id })
            ?? snapshot
    }
}
