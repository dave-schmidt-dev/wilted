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

    static func focusedStoryOffset(leadingEdge: CGFloat, leftInset: CGFloat, loopWidth: CGFloat) -> CGFloat {
        min(max(0, leadingEdge - leftInset), max(0, loopWidth - 1))
    }
}

struct WiltedMacHeadlineTickerRunAnchor: Equatable {
    let offset: CGFloat
    let since: Date
}

/// How the crawl layer is animated. Pure, so a test pins the speed and the seamless wrap.
struct WiltedMacHeadlineTickerMarqueeTiming: Equatable {
    let loopWidth: CGFloat
    /// Distance into the loop at the moment the animation starts.
    let phase: CGFloat

    init(anchor: WiltedMacHeadlineTickerRunAnchor, now: Date, loopWidth: CGFloat) {
        self.loopWidth = loopWidth
        phase = WiltedMacHeadlineTickerMotion.wrapOffset(
            anchor.offset + CGFloat(max(0, now.timeIntervalSince(anchor.since)))
                * WiltedMacHeadlineTickerMotion.steadySpeed,
            loopWidth: loopWidth)
    }

    /// Seconds for one full loop at the steady speed.
    var duration: CFTimeInterval { CFTimeInterval(loopWidth / WiltedMacHeadlineTickerMotion.steadySpeed) }
    /// Starting point inside the repeating animation.
    var timeOffset: CFTimeInterval { CFTimeInterval(phase / WiltedMacHeadlineTickerMotion.steadySpeed) }
}

struct WiltedMacHeadlineTickerMotionState {
    private(set) var accumulatedOffset: CGFloat = 0
    private var resumeDate: Date?

    /// Where the crawl stood when it last started moving, or nil while it stands still. The
    /// Core Animation crawl derives its phase from this, so both clocks agree.
    var runningAnchor: WiltedMacHeadlineTickerRunAnchor? {
        resumeDate.map { WiltedMacHeadlineTickerRunAnchor(offset: accumulatedOffset, since: $0) }
    }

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
