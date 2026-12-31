import SwiftUI

/// Work and Transcript share the second column when it fits beside Ready.
enum WiltedMacLarderLayout {
    static let listMinimumWidth: CGFloat = 480
    static let dividerWidth: CGFloat = 1
    static let paneWidth: ClosedRange<CGFloat> = 320...400
    static let paneShare: CGFloat = 0.30
    static func paneColumnWidth(detailWidth: CGFloat) -> CGFloat {
        min(max(detailWidth * paneShare, paneWidth.lowerBound), paneWidth.upperBound)
    }
    static func listColumnWidth(detailWidth: CGFloat) -> CGFloat {
        max(0, detailWidth - paneColumnWidth(detailWidth: detailWidth) - dividerWidth)
    }
    static func workWidth(_ window: CGFloat, scale: WiltedTheme.TextScale) -> CGFloat {
        max(WiltedTheme.scaled(320, scale: scale), paneColumnWidth(detailWidth: window - 96))
    }
}

/// What the wide Larder's second column shows. Work alone keeps its list and
/// offers no switch. While something plays the column always offers Work and
/// the live transcript. Quiet queues open on the transcript. Active jobs,
/// failures and a Larder search open on Work. An explicit choice wins.
struct WiltedMacLarderSidePane: Equatable {
    let content: WiltedMacNavigationState.LarderPane
    let offersSwitch: Bool
    /// False under the full reader, which already shows its own transcript.
    let mountsTranscript: Bool

    static func resolve(
        wide: Bool, playing: Bool, workCount: Int, hasAttention: Bool, searching: Bool,
        choice: WiltedMacNavigationState.LarderPane?, readerOpen: Bool
    ) -> WiltedMacLarderSidePane? {
        guard wide else { return nil }
        guard playing else {
            guard workCount > 0 || searching else { return nil }
            return WiltedMacLarderSidePane(content: .work, offersSwitch: false, mountsTranscript: false)
        }
        let content = choice ?? (hasAttention || searching ? .work : .transcript)
        return WiltedMacLarderSidePane(
            content: content, offersSwitch: true, mountsTranscript: content == .transcript && !readerOpen)
    }
}

/// The saved rail preference now controls toolbar labels. Pane mode describes
/// the work list: alongside Ready or presented from the counted Work button.
enum WiltedMacSidebarMode: Equatable { case full, rail }
enum WiltedMacPaneMode: Equatable { case side, bottom }

struct WiltedMacShellLayout: Equatable {
    let sidebar: WiltedMacSidebarMode
    let pane: WiltedMacPaneMode

    /// Legacy geometry constants keep the same minimum width on upgrade.
    static let railWidth: CGFloat = 56
    /// The labelled sidebar's ideal width; the column may be dragged within
    /// `sidebarWidth`, which the thresholds do not chase.
    static let sidebarIdealWidth: CGFloat = 168
    static let sidebarWidth: ClosedRange<CGFloat> = 150...220
    /// Room left over beyond the columns themselves.
    static let slack: CGFloat = 40

    /// Allow the destination labels and the toolbar utilities to coexist
    /// without reserving the width of the former sidebar.
    static func fullSidebarMinimumWidth(scale: WiltedTheme.TextScale = .standard) -> CGFloat {
        sidePaneMinimumWidth(scale: scale) + 80
    }

    /// Below this width Work opens from the task controls.
    static func sidePaneMinimumWidth(scale: WiltedTheme.TextScale = .standard) -> CGFloat {
        railWidth + sideContentWidth(scale: scale)
    }

    /// Preserve the existing resizable window minimum.
    static func windowMinimumWidth(scale: WiltedTheme.TextScale = .standard) -> CGFloat {
        railWidth + WiltedTheme.scaled(WiltedMacLarderLayout.listMinimumWidth, scale: scale) + slack
    }

    /// Below this height no destination fits above the player, so the window becomes the mini player.
    static let miniPlayerHeight: CGFloat = 320

    /// The shortest window: the mini player's one row. The headline ticker sits below it.
    static func windowMinimumHeight(scale: WiltedTheme.TextScale = .standard) -> CGFloat {
        WiltedTheme.scaled(64, scale: scale)
    }

    /// Zero is a window that has not been measured yet, never a short one.
    static func showsMiniPlayer(windowHeight: CGFloat) -> Bool {
        windowHeight > 0 && windowHeight < miniPlayerHeight
    }

    private static func sideContentWidth(scale: WiltedTheme.TextScale) -> CGFloat {
        WiltedTheme.scaled(576 + 320, scale: scale) + 96 - railWidth
    }

    static func resolve(
        windowWidth: CGFloat, scale: WiltedTheme.TextScale = .standard, sidebarVisible: Bool = true
    ) -> WiltedMacShellLayout {
        if sidebarVisible && windowWidth >= fullSidebarMinimumWidth(scale: scale) {
            return WiltedMacShellLayout(sidebar: .full, pane: .side)
        }
        if windowWidth >= sidePaneMinimumWidth(scale: scale) {
            return WiltedMacShellLayout(sidebar: .rail, pane: .side)
        }
        return WiltedMacShellLayout(sidebar: .rail, pane: .bottom)
    }

    /// The one placement rule: every destination places the player and the
    /// sidebar identically at the same window width. The destination is a
    /// parameter so the rule is a tested contract the root view calls, not an
    /// assumption spread over three call sites.
    static func resolve(
        for destination: WiltedMacNavigation, windowWidth: CGFloat,
        scale: WiltedTheme.TextScale = .standard, sidebarVisible: Bool = true
    ) -> WiltedMacShellLayout {
        _ = destination
        return resolve(windowWidth: windowWidth, scale: scale, sidebarVisible: sidebarVisible)
    }
}
