import AppKit
import SwiftUI
import WiltedLibrary

private struct WiltedMacHeadlineTickerWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private struct WiltedMacHeadlineTickerPositionsKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

/// One static copy of the crawl's headlines. Timeline updates move this view as a unit.
private struct WiltedMacHeadlineTickerSequence: View {
    let model: WiltedMacModel
    let stories: [LibraryHeadlineStory]
    let isKeyboardSequence: Bool
    let copyIndex: Int
    @Binding var selectedStorySnapshot: LibraryHeadlineStory?
    @FocusState.Binding var focusedStoryID: String?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: WiltedTheme.Spacing.medium) {
            ForEach(stories) { story in
                Button {
                    selectedStorySnapshot = story
                } label: {
                    HStack(spacing: WiltedTheme.Spacing.xSmall) {
                        Text(story.publisherName)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        Text(story.title)
                            .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                    }
                    .wiltedFont(.utility)
                    .padding(.horizontal, WiltedTheme.Spacing.small)
                    .padding(.vertical, WiltedTheme.Spacing.xSmall)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .contextMenu {
                    WiltedMacTickerStoryMenu(model: model, snapshot: story)
                }
                .help("Open story actions")
                .accessibilityLabel(WiltedMacHeadlineTicker.storyAccessibilityLabel(story))
                .accessibilityIdentifier("wilted-headline-ticker-story-\(story.id)-copy-\(copyIndex)")
                .modifier(TickerKeyboardAccess(
                    isKeyboardSequence: isKeyboardSequence,
                    storyID: story.id,
                    focusedStoryID: $focusedStoryID
                ))
                .background {
                    GeometryReader { geometry in
                        if isKeyboardSequence {
                            Color.clear.preference(
                                key: WiltedMacHeadlineTickerPositionsKey.self,
                                value: [story.id: geometry.frame(in: .named("ticker-sequence")).minX]
                            )
                        } else {
                            Color.clear
                        }
                    }
                }

                Text(WiltedMacHeadlineTickerMotion.separator)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.steel, scheme: colorScheme))
                    .accessibilityHidden(true)
            }
        }
        .fixedSize()
        .padding(.trailing, WiltedTheme.Spacing.medium)
        .coordinateSpace(name: "ticker-sequence")
    }
}

private struct TickerKeyboardAccess: ViewModifier {
    let isKeyboardSequence: Bool
    let storyID: String
    @FocusState.Binding var focusedStoryID: String?

    func body(content: Content) -> some View {
        if isKeyboardSequence {
            content
                .focused($focusedStoryID, equals: storyID)
                .accessibilityHint(WiltedMacHeadlineTicker.storyAccessibilityHint)
        } else {
            content
                .focusable(false)
                .accessibilityHidden(true)
        }
    }
}

/// Reports whether the hosting window can be seen (not minimized, hidden or fully covered).
/// It reports only on changes, so a window that has not changed state stays "visible".
private struct WiltedMacWindowVisibilityReader: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self, selector: #selector(occlusionChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }

        @objc private func occlusionChanged(_ note: Notification) {
            guard let window = note.object as? NSWindow else { return }
            onChange?(window.occlusionState.contains(.visible))
        }
    }
}

/// A continuous, seamless crawl with two layers. While it moves, a plain-text layer slides under a
/// repeating Core Animation, so the window's SwiftUI graph does no work per frame. The interactive
/// copies (buttons, menus, focus, accessibility) stay put and invisible while it moves and take
/// over, at the same position, whenever it pauses. Hovering, focusing and opening a story all
/// pause it, so nothing needs a click while it moves.
private struct WiltedMacHeadlineTickerCrawl: View {
    let model: WiltedMacModel
    let stories: [LibraryHeadlineStory]
    let isPaused: Bool
    let plainLayerOnlyForTesting: Bool
    @Binding var selectedStorySnapshot: LibraryHeadlineStory?
    @FocusState.Binding var focusedStoryID: String?

    @State private var measuredSequenceWidth: CGFloat = 0
    @State private var storyLeadingEdges: [String: CGFloat] = [:]
    @State private var motion = WiltedMacHeadlineTickerMotionState()
    @State private var isWindowVisible = true

    private var loopWidth: CGFloat {
        measuredSequenceWidth > 0
            ? measuredSequenceWidth
            : WiltedMacHeadlineTickerMotion.estimatedSequenceWidth(for: stories)
    }

    /// The crawl stands still while nothing can see it.
    private var isStill: Bool { isPaused || !isWindowVisible }

    /// Leading edge of each story in one copy, or nil until every story has been measured.
    private var orderedEdges: [CGFloat]? {
        let edges = stories.compactMap { storyLeadingEdges[$0.id] }
        return edges.count == stories.count ? edges : nil
    }

    var body: some View {
        GeometryReader { geometry in
            let copies = WiltedMacHeadlineTickerMotion.copiesNeeded(
                containerWidth: geometry.size.width, loopWidth: loopWidth)
            let edges = orderedEdges
            let showsInteractive = !plainLayerOnlyForTesting && (isPaused || edges == nil)
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(0..<copies, id: \.self) { index in
                        WiltedMacHeadlineTickerSequence(
                            model: model,
                            stories: stories,
                            isKeyboardSequence: index == 0,
                            copyIndex: index,
                            selectedStorySnapshot: $selectedStorySnapshot,
                            focusedStoryID: $focusedStoryID
                        )
                    }
                }
                .fixedSize()
                .offset(x: showsInteractive ? -motion.accumulatedOffset : 0)
                .opacity(showsInteractive ? 1 : 0)
                .allowsHitTesting(showsInteractive)
                .frame(height: geometry.size.height, alignment: .center)

                if let edges {
                    WiltedMacHeadlineTickerMarquee(
                        stories: stories, edges: edges, loopWidth: loopWidth, copies: copies,
                        height: geometry.size.height, restOffset: motion.accumulatedOffset,
                        anchor: isStill ? nil : motion.runningAnchor,
                        isVisible: plainLayerOnlyForTesting || !isPaused
                    )
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .leading)
            .contentShape(Rectangle())
            .clipped()
        }
        .frame(height: 26)
        .contentShape(Rectangle())
        .clipped()
        .background {
            WiltedMacHeadlineTickerSequence(
                model: model,
                stories: stories,
                isKeyboardSequence: false,
                copyIndex: -1,
                selectedStorySnapshot: $selectedStorySnapshot,
                focusedStoryID: $focusedStoryID
            )
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: WiltedMacHeadlineTickerWidthKey.self, value: geometry.size.width)
                }
            }
            .hidden()
            .accessibilityHidden(true)
        }
        .onPreferenceChange(WiltedMacHeadlineTickerWidthKey.self) { width in
            if width > 0 && abs(measuredSequenceWidth - width) > 0.5 {
                measuredSequenceWidth = width
            }
        }
        .onPreferenceChange(WiltedMacHeadlineTickerPositionsKey.self) { positions in
            storyLeadingEdges = positions
            revealFocusedStoryIfNeeded()
        }
        .background {
            WiltedMacWindowVisibilityReader { isWindowVisible = $0 }
        }
        .onAppear {
            if !isStill { motion.resume(at: Date()) }
        }
        .onChange(of: isStill) { _, paused in
            let now = Date()
            if paused {
                motion.pause(at: now, loopWidth: loopWidth)
            } else {
                motion.resume(at: now)
            }
        }
        .onChange(of: focusedStoryID) { _, _ in
            revealFocusedStoryIfNeeded()
        }
    }

    private func revealFocusedStoryIfNeeded() {
        guard let focusedStoryID, let leadingEdge = storyLeadingEdges[focusedStoryID] else { return }
        let leftInset = WiltedTheme.Spacing.small
        motion.revealFocusedStory(
            at: WiltedMacHeadlineTickerMotion.focusedStoryOffset(
                leadingEdge: leadingEdge, leftInset: leftInset, loopWidth: loopWidth),
            loopWidth: loopWidth
        )
    }
}

/// A compact, optional ticker for opening recent headlines without interrupting playback.
struct WiltedMacHeadlineTicker: View {
    @Bindable private var model: WiltedMacModel
    private let stories: [LibraryHeadlineStory]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedStorySnapshot: LibraryHeadlineStory?
    @State private var isHovering = false
    @State private var sequencePin = WiltedMacHeadlineTickerSequencePin()
    @FocusState private var focusedStoryID: String?
    private let motionPausedForTesting: Bool
    private let plainLayerOnlyForTesting: Bool

    static func storyAccessibilityLabel(_ story: LibraryHeadlineStory) -> String {
        "\(story.publisherName): \(story.title)"
    }

    static let storyAccessibilityHint =
        "Show story actions. Read the article, queue audio after the current episode, or save it to Notebook."

    init(model: WiltedMacModel, stories: [LibraryHeadlineStory]) {
        self.init(model: model, stories: stories, motionPausedForTesting: false)
    }

    init(
        model: WiltedMacModel, stories: [LibraryHeadlineStory], motionPausedForTesting: Bool,
        plainLayerOnlyForTesting: Bool = false
    ) {
        _model = Bindable(model)
        self.stories = Array(stories.prefix(20))
        self.motionPausedForTesting = motionPausedForTesting
        self.plainLayerOnlyForTesting = plainLayerOnlyForTesting
    }

    private var autoScrollEnabled: Bool {
        !motionPausedForTesting && WiltedMacHeadlineTickerMotion.shouldAutoScroll(
            reduceMotion: reduceMotion,
            isHovering: isHovering,
            hasKeyboardFocus: focusedStoryID != nil,
            isPresentingStory: selectedStorySnapshot != nil,
            storyCount: visibleStories.count)
    }

    private var visibleStories: [LibraryHeadlineStory] {
        sequencePin.stories(current: stories)
    }

    var body: some View {
        HStack(spacing: WiltedTheme.Spacing.medium) {
            Label("Headlines", systemImage: "newspaper")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize()

            if stories.isEmpty {
                Text("No recent stories yet")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            } else {
                WiltedMacHeadlineTickerCrawl(
                    model: model,
                    stories: visibleStories,
                    isPaused: !autoScrollEnabled,
                    plainLayerOnlyForTesting: plainLayerOnlyForTesting,
                    selectedStorySnapshot: $selectedStorySnapshot,
                    focusedStoryID: $focusedStoryID
                )
                .accessibilityIdentifier("wilted-headline-ticker-stories")
            }
        }
        .padding(.horizontal, WiltedTheme.Spacing.medium)
        .padding(.vertical, WiltedTheme.Spacing.xSmall)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .overlay(alignment: .top) {
            WiltedTheme.color(.steel, scheme: colorScheme).frame(height: 1)
        }
        .onHover { hovering in
            if hovering {
                sequencePin.pin(visibleStories)
            } else if selectedStorySnapshot == nil && focusedStoryID == nil {
                sequencePin.release()
            }
            isHovering = hovering
        }
        .popover(item: $selectedStorySnapshot, arrowEdge: .bottom) { snapshot in
            storyActions(for: snapshot)
        }
        .onChange(of: selectedStorySnapshot) { _, snapshot in
            if snapshot != nil {
                sequencePin.pin(visibleStories)
            } else if !isHovering && focusedStoryID == nil {
                sequencePin.release()
            }
        }
        .onChange(of: focusedStoryID) { _, storyID in
            if storyID != nil {
                sequencePin.pin(visibleStories)
            } else if !isHovering && selectedStorySnapshot == nil {
                sequencePin.release()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-headline-ticker")
    }

    @ViewBuilder
    func storyActions(for snapshot: LibraryHeadlineStory) -> some View {
        let story = WiltedMacHeadlineTickerSelection.currentStory(
            matching: snapshot, in: model.headlineCatalogState.projection)
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            WiltedMacTickerAddToLarder(model: model, story: story)
            WiltedMacPlayerHeadlineCard(
                model: model,
                story: story,
                isSpeakingHeadline: model.speakingBulletin?.kind == .headline
                    && model.speakingBulletin?.headlineStoryID == story.id,
                stopReading: model.skipSpokenBulletin)
        }
        .id(story.id)
        .frame(width: 440)
        .padding(WiltedTheme.Spacing.small)
    }
}
