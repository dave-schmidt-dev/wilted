import SwiftUI

/// What tells a reader a piece of text opens something before the pointer arrives.
enum WiltedMacTextLinkCue: Equatable {
    /// The text keeps its own color and a small leaf symbol follows it,
    /// for titles and names whose color carries meaning in the row.
    case symbol(String)
    /// The text itself takes the leaf color, for short inline actions.
    case tint
}

/// A text action without a web-style underline: a resting cue, then a soft
/// leaf highlight and the pointing-hand cursor under the pointer.
struct WiltedMacTextLinkStyle: ButtonStyle {
    let cue: WiltedMacTextLinkCue
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        let leaf = WiltedTheme.color(.wiltedLeaf, scheme: colorScheme)
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            switch cue {
            case .symbol(let name):
                configuration.label
                Image(systemName: name)
                    .imageScale(.small)
                    .foregroundStyle(leaf)
                    .accessibilityHidden(true)
            case .tint:
                configuration.label
                    .foregroundStyle(leaf)
            }
        }
        // A macOS button centers a wrapped label's lines; titles read with the
        // left-aligned text beneath them.
        .multilineTextAlignment(.leading)
        // Drawn outside the label's frame so hovering never moves the row.
        .background {
            RoundedRectangle(cornerRadius: 4)
                .fill(leaf.opacity(configuration.isPressed ? 0.28 : 0.16))
                .padding(.horizontal, -4)
                .padding(.vertical, -1)
                .opacity(isHovering || configuration.isPressed ? 1 : 0)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .wiltedLinkPointer()
    }
}

private extension View {
    @ViewBuilder func wiltedLinkPointer() -> some View {
        if #available(macOS 15.0, *) {
            pointerStyle(.link)
        } else {
            self
        }
    }
}

extension View {
    /// Marks a text action with a resting cue and a hover highlight, never an underline.
    func wiltedTextLink(_ cue: WiltedMacTextLinkCue = .tint) -> some View {
        buttonStyle(WiltedMacTextLinkStyle(cue: cue))
    }
}
