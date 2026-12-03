import AppKit
import SwiftUI
import WiltedLibrary

/// The look of one story while the crawl moves: the same text and spacing as its button, with none
/// of the interaction machinery. The interactive copy takes over whenever the crawl is paused.
struct WiltedMacHeadlineTickerPlainStory: View {
    let story: LibraryHeadlineStory
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: WiltedTheme.Spacing.medium) {
            HStack(spacing: WiltedTheme.Spacing.xSmall) {
                Text(story.publisherName)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                Text(story.title)
                    .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
            }
            .wiltedFont(.utility)
            .padding(.horizontal, WiltedTheme.Spacing.small)
            .padding(.vertical, WiltedTheme.Spacing.xSmall)

            Text(WiltedMacHeadlineTickerMotion.separator)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.steel, scheme: colorScheme))
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// The moving crawl, drawn once and moved by Core Animation. Each story is rendered a single time
/// into its own small hosting view; one repeating linear animation on the track layer then slides
/// the whole row. The window's SwiftUI graph does no work per frame while it crawls, which a
/// per-frame `TimelineView` could not avoid.
struct WiltedMacHeadlineTickerMarquee: NSViewRepresentable {
    static let animationKey = "wilted-headline-ticker-crawl"

    let stories: [LibraryHeadlineStory]
    /// Leading edge of each story within one copy, in the same order as `stories`.
    let edges: [CGFloat]
    let loopWidth: CGFloat
    let copies: Int
    let height: CGFloat
    /// Where the crawl stands when it is not running.
    let restOffset: CGFloat
    /// Set while the crawl moves.
    let anchor: WiltedMacHeadlineTickerRunAnchor?
    let isVisible: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.wiltedTextScale) private var textScale

    func makeNSView(context: Context) -> TrackHostView { TrackHostView() }

    func updateNSView(_ view: TrackHostView, context: Context) {
        view.isHidden = !isVisible
        view.rebuildIfNeeded(
            key: ContentKey(
                stories: stories, edges: edges, loopWidth: loopWidth, copies: copies, height: height,
                scheme: colorScheme),
            makeRoot: { [colorScheme, textScale] story in
                AnyView(WiltedMacHeadlineTickerPlainStory(story: story)
                    .environment(\.colorScheme, colorScheme)
                    .environment(\.wiltedTextScale, textScale))
            })
        view.applyMotion(restOffset: restOffset, anchor: anchor, loopWidth: loopWidth)
    }

    struct ContentKey: Equatable {
        let stories: [LibraryHeadlineStory]
        let edges: [CGFloat]
        let loopWidth: CGFloat
        let copies: Int
        let height: CGFloat
        let scheme: ColorScheme
    }

    /// Never takes a click, hover or accessibility focus: the interactive copies own all of it.
    final class TrackHostView: NSView {
        private let track = NSView()
        private var contentKey: ContentKey?
        private var appliedMotion: AppliedMotion?

        private struct AppliedMotion: Equatable {
            let restOffset: CGFloat
            let anchor: WiltedMacHeadlineTickerRunAnchor?
            let loopWidth: CGFloat
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
            track.wantsLayer = true
            addSubview(track)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// The running animation's duration and phase, for tests.
        var runningAnimation: CABasicAnimation? {
            track.layer?.animation(forKey: WiltedMacHeadlineTickerMarquee.animationKey) as? CABasicAnimation
        }

        func rebuildIfNeeded(key: ContentKey, makeRoot: (LibraryHeadlineStory) -> AnyView) {
            guard key != contentKey else { return }
            contentKey = key
            appliedMotion = nil
            track.subviews.forEach { $0.removeFromSuperview() }
            guard key.edges.count == key.stories.count else { return }
            track.frame = NSRect(x: 0, y: 0, width: key.loopWidth * CGFloat(key.copies), height: key.height)
            for copy in 0..<key.copies {
                for (index, story) in key.stories.enumerated() {
                    let host = NSHostingView(rootView: makeRoot(story))
                    host.setAccessibilityElement(false)
                    let size = host.fittingSize
                    host.frame = NSRect(
                        x: CGFloat(copy) * key.loopWidth + key.edges[index],
                        y: (key.height - size.height) / 2, width: size.width, height: size.height)
                    track.addSubview(host)
                }
            }
        }

        func applyMotion(restOffset: CGFloat, anchor: WiltedMacHeadlineTickerRunAnchor?, loopWidth: CGFloat) {
            let motion = AppliedMotion(restOffset: restOffset, anchor: anchor, loopWidth: loopWidth)
            guard motion != appliedMotion, let layer = track.layer else { return }
            appliedMotion = motion
            layer.removeAnimation(forKey: WiltedMacHeadlineTickerMarquee.animationKey)
            guard let anchor, loopWidth > 0 else {
                layer.transform = CATransform3DMakeTranslation(-restOffset, 0, 0)
                return
            }
            let timing = WiltedMacHeadlineTickerMarqueeTiming(anchor: anchor, now: Date(), loopWidth: loopWidth)
            layer.transform = CATransform3DMakeTranslation(-timing.phase, 0, 0)
            let animation = CABasicAnimation(keyPath: "transform.translation.x")
            animation.fromValue = 0
            animation.toValue = -loopWidth
            animation.duration = timing.duration
            animation.timeOffset = timing.timeOffset
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: WiltedMacHeadlineTickerMarquee.animationKey)
        }
    }
}
