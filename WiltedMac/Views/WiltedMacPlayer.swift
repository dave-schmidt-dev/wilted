import AppKit
import SwiftUI
import WiltedDomain

// MARK: - Persistent Player
/// Reader modes available from the persistent transport.
enum WiltedMacPlayerSection: String, Hashable, CaseIterable {
    case transcript
    case notes

    var title: String {
        switch self {
        case .transcript: "Transcript"
        case .notes: "Notes"
        }
    }

    var expandedAccessibilityIdentifier: String {
        switch self {
        case .transcript: "wilted-player-transcript-expanded"
        case .notes: "wilted-player-notes-expanded"
        }
    }
}

enum WiltedMacPlayerLayout: Equatable {
    case rail
    /// One row, for a window too short for a destination.
    case mini
}

struct WiltedMacCompactPlayer: View {
    @Bindable var model: WiltedMacModel
    @Binding var presentation: WiltedMacPlayerSection?
    private let focusRequest: WiltedMacPlayerSection?

    init(model: WiltedMacModel) {
        self.model = model
        _presentation = .constant(nil)
        focusRequest = nil
    }

    init(
        model: WiltedMacModel,
        presentation: Binding<WiltedMacPlayerSection?>,
        focusRequest: WiltedMacPlayerSection?
    ) {
        self.model = model
        _presentation = presentation
        self.focusRequest = focusRequest
    }

    var body: some View {
        WiltedMacPlayerContent(
            model: model,
            presentation: $presentation,
            layout: .rail,
            focusRequest: focusRequest
        )
        .padding(.horizontal, WiltedTheme.Spacing.medium)
        .padding(.vertical, WiltedTheme.Spacing.small)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Playback rail")
        .accessibilityValue(presentation == nil ? "Collapsed" : "Expanded")
        .accessibilityIdentifier("wilted-compact-player")
    }

    @Environment(\.colorScheme) private var colorScheme

}

/// All a short window shows above the headline ticker: what is playing and its transport.
struct WiltedMacMiniPlayer: View {
    @Bindable var model: WiltedMacModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        WiltedMacPlayerContent(
            model: model, presentation: .constant(nil), layout: .mini, focusRequest: nil
        )
        .padding(.horizontal, WiltedTheme.Spacing.medium)
        .padding(.vertical, WiltedTheme.Spacing.small)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-mini-player")
    }
}
