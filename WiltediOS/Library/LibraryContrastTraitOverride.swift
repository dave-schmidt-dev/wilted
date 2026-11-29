import SwiftUI
import UIKit

/// Applies Wilted's Higher choice at the window so the root and its sheets
/// inherit the same UIKit contrast trait.
struct LibraryContrastTraitOverride: UIViewRepresentable {
    let preference: WiltedTheme.Contrast

    func makeUIView(context: Context) -> ContrastTraitBridgeView {
        ContrastTraitBridgeView(preference: preference)
    }

    func updateUIView(_ view: ContrastTraitBridgeView, context: Context) {
        view.preference = preference
        view.applyPreference()
    }
}

@MainActor
final class ContrastTraitBridgeView: UIView {
    var preference: WiltedTheme.Contrast
    private weak var appliedWindow: UIWindow?

    init(preference: WiltedTheme.Contrast) {
        self.preference = preference
        super.init(frame: .zero)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyPreference()
    }

    func applyPreference() {
        if appliedWindow !== window {
            appliedWindow?.traitOverrides.remove(UITraitAccessibilityContrast.self)
            appliedWindow = window
        }
        guard let window else { return }
        if preference == .higher {
            window.traitOverrides.accessibilityContrast = .high
        } else {
            window.traitOverrides.remove(UITraitAccessibilityContrast.self)
        }
    }
}
