import SwiftUI

/// The same quiet saved-time line on the shelf and in the player. A compact line (the narrow
/// Larder row) shows only the total and offers the ads-and-pauses breakdown on hover.
struct WiltedMacSavedTimeLine: View {
    let text: String?
    let identifier: String
    var compact = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let text {
            Text(compact ? Self.total(of: text) : text)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .lineLimit(1)
                .help(text)
                .accessibilityLabel(text)
                .accessibilityIdentifier(identifier)
        }
    }

    /// "Saved 13 min 43 sec: 12 min 6 sec of ads, …" becomes "Saved 13 min 43 sec".
    static func total(of summary: String) -> String {
        guard let colon = summary.firstIndex(of: ":") else { return summary }
        return String(summary[..<colon])
    }
}
