import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
#if canImport(CoreText)
import CoreText
import OSLog
#endif

/// The visual vocabulary shared by the Mac producer and iPhone listener.
///
/// `WiltedTheme` keeps color selection in one place while retaining a pure
/// numeric palette for contrast tests. The light leaf is intentionally darker
/// than the identity leaf used on the dark page so it remains readable on
/// paper without turning the interface into a green-on-green theme.
public enum WiltedTheme {
    public enum ColorToken: String, CaseIterable, Sendable {
        case page
        case card
        case primaryText
        case secondaryText
        case wiltedLeaf
        case progress
        case steel
        case success
        case stale
        case degraded
        case error
    }

    public enum TypographyRole: String, CaseIterable, Sendable {
        case display
        case title
        case body
        case utility
        case caption
    }

    /// How much bigger than the platform's own text the app draws itself.
    ///
    /// macOS has no Dynamic Type: the pixel gate renders every state at both
    /// `.medium` and `.xxxLarge` and all 38 pairs are byte-identical, so
    /// `.dynamicTypeSize` cannot carry this on the Mac and the app has to own
    /// the scale. `standard` is the platform's own sizing, kept exactly --
    /// it returns the same semantic fonts the app used before there was a
    /// choice -- so it stays the reference the other steps are measured from.
    public enum TextScale: String, CaseIterable, Sendable, Identifiable {
        case standard
        case large
        case larger
        case largest

        public var id: String { rawValue }

        public var multiplier: CGFloat {
            switch self {
            case .standard: 1.0
            case .large: 1.2
            case .larger: 1.4
            case .largest: 1.6
            }
        }

        /// What the setting calls each step. `standard` says whose standard it
        /// is, because on a Mac 13pt body text is the system's choice, not ours.
        public var label: String {
            switch self {
            case .standard: "System"
            case .large: "Large"
            case .larger: "Larger"
            case .largest: "Largest"
            }
        }
    }

    /// Which palette draws the interface. `system` follows the platform's own
    /// Increase Contrast setting; `higher` asks for the increased palette even
    /// when the platform has not. Either source selects the same strong
    /// palette, so the two cannot disagree about what "higher" means.
    public enum Contrast: String, CaseIterable, Sendable, Identifiable {
        case system
        case higher

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .system: "System"
            case .higher: "Higher contrast"
            }
        }
    }

    /// Which typeface draws reading text: transcript prose, transcript cue
    /// text, and Notebook excerpts and notes. Every other surface keeps the
    /// platform's own font at the reader's chosen scale.
    ///
    /// `openDyslexic` is the pinned upstream regular face bundled in
    /// `Shared/Fonts`, registered for this process at launch. It is not
    /// installed system-wide, and both native test targets assert the bundled
    /// file's digest and identity.
    public enum ReadingFont: String, CaseIterable, Sendable, Identifiable {
        case system
        case openDyslexic

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .system: "System"
            case .openDyslexic: "OpenDyslexic"
            }
        }

        /// The face SwiftUI asks CoreText for; nil keeps the platform's font.
        public var postScriptName: String? {
            switch self {
            case .system: nil
            case .openDyslexic: Self.bundledPostScriptName
            }
        }

        public static let bundledPostScriptName = "OpenDyslexic-Regular"
        public static let bundledResourceName = "OpenDyslexic-Regular"
        public static let bundledResourceExtension = "otf"
    }

    public enum Spacing {
        public static let xSmall: CGFloat = 4
        public static let small: CGFloat = 8
        public static let medium: CGFloat = 12
        public static let large: CGFloat = 16
        public static let xLarge: CGFloat = 24
        public static let section: CGFloat = 32
        public static let minimumTouchTarget: CGFloat = 44
    }

    /// Dark Zero Delta values from the native MVP design contract.
    public static let darkHex: [ColorToken: UInt32] = [
        .page: 0x0D110F,
        .card: 0x151B17,
        .primaryText: 0xECF2ED,
        .secondaryText: 0x92A398,
        .wiltedLeaf: 0x7FD48C,
        .progress: 0x4FB477,
        .steel: 0x26332C,
        .success: 0x6FCF97,
        .stale: 0xE8C468,
        .degraded: 0xE79A5C,
        .error: 0xF08585
    ]

    /// Accessible paper values. `wiltedLeaf` is frozen at #4D6B22 by the
    /// contrast tests in both native test targets.
    public static let lightHex: [ColorToken: UInt32] = [
        .page: 0xF4F7F3,
        .card: 0xFFFFFF,
        .primaryText: 0x141815,
        .secondaryText: 0x4F5D54,
        .wiltedLeaf: 0x4D6B22,
        .progress: 0x1E6F4C,
        .steel: 0xC3D2C7,
        .success: 0x1F6B3C,
        .stale: 0x7A5900,
        .degraded: 0x9A4B00,
        .error: 0xA93030
    ]

    /// The stronger palette used when either the platform's Increase Contrast
    /// setting is on or the reader chooses Higher in Wilted. Every body token
    /// clears 7:1 against both surfaces, and the steel boundary clears 3:1, so
    /// the choice is a real increase rather than a tint shift.
    public static let higherContrastDarkHex: [ColorToken: UInt32] = [
        .page: 0x000000,
        .card: 0x0A0F0C,
        .primaryText: 0xFFFFFF,
        .secondaryText: 0xC9D7CC,
        .wiltedLeaf: 0x9BE6A8,
        .progress: 0x5FD18F,
        .steel: 0x5F7567,
        .success: 0x86E3AD,
        .stale: 0xF5D98A,
        .degraded: 0xF2AE78,
        .error: 0xF7A3A3
    ]

    public static let higherContrastLightHex: [ColorToken: UInt32] = [
        .page: 0xFFFFFF,
        .card: 0xF2F5F1,
        .primaryText: 0x000000,
        .secondaryText: 0x22302A,
        .wiltedLeaf: 0x2C470D,
        .progress: 0x0E4D32,
        .steel: 0x6B7D70,
        .success: 0x0F4D28,
        .stale: 0x5A3F00,
        .degraded: 0x6E3200,
        .error: 0x7A1414
    ]

    /// Whether this platform participates in the increase-contrast choice.
    /// The Watch remote keeps the original tokens for this release: it has no
    /// setting of its own, and its small screen is not part of the reviewed
    /// palette change.
    public static var allowsIncreasedContrast: Bool {
#if os(watchOS)
        false
#else
        true
#endif
    }

    /// Selects the palette from the reader's choice and the platform signal.
    /// Pure so the combination is asserted directly instead of inferred from a
    /// rendered pixel.
    public static func effectiveContrast(
        preference: Contrast, system: Contrast
    ) -> Contrast {
        effectiveContrast(
            preference: preference, system: system,
            allowsIncreasedContrast: allowsIncreasedContrast)
    }

    public static func effectiveContrast(
        preference: Contrast, system: Contrast, allowsIncreasedContrast: Bool
    ) -> Contrast {
        guard allowsIncreasedContrast else { return .system }
        return preference == .higher || system == .higher ? .higher : .system
    }

    public static func effectiveContrast(
        preference: Contrast, system: ColorSchemeContrast
    ) -> Contrast {
        effectiveContrast(
            preference: preference, system: system == .increased ? .higher : .system)
    }

    /// A color that resolves its token against the environment at draw time.
    ///
    /// The previous implementation returned a fixed sRGB `Color`, so a reader
    /// changing the platform's contrast setting, or the app's own setting,
    /// needed every view to rebuild. A `ShapeStyle` is resolved with the
    /// current `EnvironmentValues`; SwiftUI re-resolves it when the scheme,
    /// the platform contrast, or Wilted's own `wiltedContrast` changes. The
    /// `scheme` parameter remains for callers that already hold the window's
    /// scheme, and `nil` reads it from the environment.
    public static func color(_ token: ColorToken, scheme: ColorScheme) -> Color {
        Color(WiltedColorStyle(token: token, scheme: scheme))
    }

    public static func color(_ token: ColorToken) -> Color {
        Color(WiltedColorStyle(token: token, scheme: nil))
    }

    public static func hex(for token: ColorToken, scheme: ColorScheme) -> UInt32 {
        hex(for: token, scheme: scheme, contrast: .system)
    }

    public static func hex(
        for token: ColorToken, scheme: ColorScheme, contrast: Contrast
    ) -> UInt32 {
        let palette = switch (scheme, contrast) {
        case (.dark, .higher): higherContrastDarkHex
        case (.dark, .system): darkHex
        case (_, .higher): higherContrastLightHex
        case (_, .system): lightHex
        }
        // A token added without a higher value keeps its legible normal color
        // rather than becoming black.
        return palette[token] ?? (scheme == .dark ? darkHex : lightHex)[token] ?? 0
    }

    /// The exact color a token resolves to, in the representation SwiftUI
    /// draws. Used by both the dynamic `ShapeStyle` and the tests that freeze
    /// the default palette. `Color.Resolved` has no public memberwise
    /// initializer, so the fixed sRGB color is resolved instead of rebuilt
    /// by hand.
    public static func resolvedColor(
        _ token: ColorToken, scheme: ColorScheme, contrast: Contrast,
        in environment: EnvironmentValues = EnvironmentValues()
    ) -> Color.Resolved {
        Color(hex: hex(for: token, scheme: scheme, contrast: contrast))
            .resolve(in: environment)
    }

    /// Returns the WCAG relative-luminance contrast ratio for two sRGB colors.
    /// This pure helper lets native tests verify the palette without scraping
    /// SwiftUI's opaque `Color` representation.
    public static func contrastRatio(_ foreground: UInt32, _ background: UInt32) -> Double {
        let foregroundLuminance = relativeLuminance(foreground)
        let backgroundLuminance = relativeLuminance(background)
        let lighter = max(foregroundLuminance, backgroundLuminance)
        let darker = min(foregroundLuminance, backgroundLuminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    public static func font(_ role: TypographyRole) -> Font {
        font(role, scale: .standard)
    }

    /// The role's font at a chosen scale.
    ///
    /// At `.standard` this returns exactly what it always returned, semantic
    /// text styles included, so nothing about the platform's own rendering is
    /// reinterpreted when the reader has not asked for a change. Above it the
    /// two semantic roles have to become concrete point sizes, because a text
    /// style cannot be multiplied -- the size they resolve to is read from the
    /// platform rather than written down here, so a system that changes its
    /// own metrics moves this with it.
    public static func font(_ role: TypographyRole, scale: TextScale) -> Font {
        guard scale != .standard else {
            switch role {
            case .display:
                return .system(size: 30, weight: .semibold, design: .default)
            case .title:
                return .system(.title2, design: .default).weight(.semibold)
            case .body:
                return .system(.body, design: .default)
            case .utility:
                return .system(size: 12, weight: .medium, design: .monospaced)
            case .caption:
                return .system(.caption, design: .monospaced)
            }
        }
        let size = scaled(baseSize(role), scale: scale)
        switch role {
        case .display:
            return .system(size: size, weight: .semibold, design: .default)
        case .title:
            return .system(size: size, weight: .semibold, design: .default)
        case .body:
            return .system(size: size, design: .default)
        case .utility:
            return .system(size: size, weight: .medium, design: .monospaced)
        case .caption:
            return .system(size: size, design: .monospaced)
        }
    }

    /// The reading face at the reader's chosen app scale.
    ///
    /// `system` is exactly the existing `font(.body, scale:)` path, so an
    /// untouched preference changes nothing. `openDyslexic` starts from an
    /// explicitly category-independent design size: `UIFont.preferredFont`
    /// already includes the current Dynamic Type category, and handing that
    /// enlarged value to a `relativeTo:` custom font applies the category a
    /// second time. SwiftUI applies Dynamic Type once to the custom face, and
    /// the app scale is the only multiplier this method adds.
    public static func readingFont(_ choice: ReadingFont, scale: TextScale) -> Font {
        guard let name = choice.postScriptName else { return font(.body, scale: scale) }
        return .custom(name, size: scaled(readingDesignBodyPointSize, scale: scale), relativeTo: .body)
    }

    /// The platform's default-category body size, not its current one.
    public static let readingDesignBodyPointSize: CGFloat = {
#if os(macOS)
        13
#else
        17
#endif
    }()

    /// A fixed measurement -- an artwork tile, a symbol well -- carried up with
    /// the text so an enlarged row does not draw big words beside a small
    /// picture. Rounded, because a half-pixel frame blurs the edge it draws.
    public static func scaled(_ base: CGFloat, scale: TextScale) -> CGFloat {
        (base * scale.multiplier).rounded()
    }

    /// What the two semantic roles actually measure on this platform. The
    /// display and utility roles were always literal sizes and stay literal.
    static func baseSize(_ role: TypographyRole) -> CGFloat {
        switch role {
        case .display: 30
        case .utility: 12
        case .title: platformSize(.title2, fallback: 17)
        case .body: platformSize(.body, fallback: 13)
        case .caption: platformSize(.caption, fallback: 10)
        }
    }

    /// The roles this app names, mapped to the styles the platform names.
    enum PlatformTextStyle { case title2, body, caption }

    private static func platformSize(_ style: PlatformTextStyle, fallback: CGFloat) -> CGFloat {
#if canImport(AppKit)
        let mapped: NSFont.TextStyle = switch style {
        case .title2: .title2
        case .body: .body
        case .caption: .caption1
        }
        return NSFont.preferredFont(forTextStyle: mapped).pointSize
#elseif canImport(UIKit)
        let mapped: UIFont.TextStyle = switch style {
        case .title2: .title2
        case .body: .body
        case .caption: .caption1
        }
        return UIFont.preferredFont(forTextStyle: mapped).pointSize
#else
        return fallback
#endif
    }

    private static func relativeLuminance(_ hex: UInt32) -> Double {
        let components = [
            Double((hex >> 16) & 0xFF) / 255,
            Double((hex >> 8) & 0xFF) / 255,
            Double(hex & 0xFF) / 255
        ].map { component in
            component <= 0.04045
                ? component / 12.92
                : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * components[0] + 0.7152 * components[1] + 0.0722 * components[2]
    }
}

/// A token color resolved against the current environment.
///
/// `Color(_:)` keeps the style rather than a snapshot of one scheme, which is
/// what makes a live contrast change repaint a view whose body never ran
/// again. `Hashable` is required by that initializer and also gives SwiftUI a
/// stable identity for the token and fixed scheme.
public struct WiltedColorStyle: ShapeStyle, Hashable, Sendable {
    public typealias Resolved = Color.Resolved

    public let token: WiltedTheme.ColorToken
    /// A scheme the caller already read from the window; nil defers to the
    /// environment so the style follows a live appearance change too.
    public let scheme: ColorScheme?

    public init(token: WiltedTheme.ColorToken, scheme: ColorScheme?) {
        self.token = token
        self.scheme = scheme
    }

    public func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        WiltedTheme.resolvedColor(
            token,
            scheme: scheme ?? environment.colorScheme,
            contrast: WiltedTheme.effectiveContrast(
                preference: environment.wiltedContrast,
                system: environment.resolvedSystemContrast
            ),
            in: environment
        )
    }
}

/// The reader's contrast choice. `system` defers to the platform's Increase
/// Contrast setting; `higher` selects the increased palette regardless.
private struct WiltedContrastKey: EnvironmentKey {
    static let defaultValue: WiltedTheme.Contrast = .system
}

public extension EnvironmentValues {
    var wiltedContrast: WiltedTheme.Contrast {
        get { self[WiltedContrastKey.self] }
        set { self[WiltedContrastKey.self] = newValue }
    }
}

/// A resolved stand-in for the platform's Increase Contrast setting.
///
/// `colorSchemeContrast` is read-only, so a headless render cannot inject the
/// real platform signal. This value is nil in the app and in every ordinary
/// use; a test that needs to prove the platform branch sets it. Production
/// always follows `colorSchemeContrast`.
private struct WiltedSystemContrastKey: EnvironmentKey {
    static let defaultValue: WiltedTheme.Contrast? = nil
}

public extension EnvironmentValues {
    var wiltedSystemContrast: WiltedTheme.Contrast? {
        get { self[WiltedSystemContrastKey.self] }
        set { self[WiltedSystemContrastKey.self] = newValue }
    }

    /// The platform signal as a palette choice, with the test-only override
    /// taking precedence when one was supplied.
    var resolvedSystemContrast: WiltedTheme.Contrast {
        wiltedSystemContrast ?? (colorSchemeContrast == .increased ? .higher : .system)
    }
}

/// The app's chosen text scale, read by `wiltedFont` and by the few fixed
/// measurements that have to keep pace with it. It defaults to `.standard`,
/// so a surface that never sets it -- the iPhone listener, which already has
/// the system's own Dynamic Type -- is unchanged by any of this.
private struct WiltedTextScaleKey: EnvironmentKey {
    static let defaultValue: WiltedTheme.TextScale = .standard
}

public extension EnvironmentValues {
    var wiltedTextScale: WiltedTheme.TextScale {
        get { self[WiltedTextScaleKey.self] }
        set { self[WiltedTextScaleKey.self] = newValue }
    }
}

private struct WiltedReadingFontKey: EnvironmentKey {
    static let defaultValue: WiltedTheme.ReadingFont = .system
}

public extension EnvironmentValues {
    var wiltedReadingFont: WiltedTheme.ReadingFont {
        get { self[WiltedReadingFontKey.self] }
        set { self[WiltedReadingFontKey.self] = newValue }
    }
}

private struct WiltedFontModifier: ViewModifier {
    @Environment(\.wiltedTextScale) private var scale
    let role: WiltedTheme.TypographyRole

    func body(content: Content) -> some View {
        content.font(WiltedTheme.font(role, scale: scale))
    }
}

private struct WiltedReadingFontModifier: ViewModifier {
    @Environment(\.wiltedTextScale) private var scale
    @Environment(\.wiltedReadingFont) private var readingFont

    func body(content: Content) -> some View {
        content.font(WiltedTheme.readingFont(readingFont, scale: scale))
    }
}

private struct WiltedScaledSquare: ViewModifier {
    @Environment(\.wiltedTextScale) private var scale
    let base: CGFloat

    func body(content: Content) -> some View {
        let side = WiltedTheme.scaled(base, scale: scale)
        return content.frame(width: side, height: side)
    }
}

public extension View {
    /// A square well -- artwork, a transport glyph -- that grows with the text
    /// around it. A fixed frame would clip a symbol once the font moved.
    func wiltedSquare(_ base: CGFloat) -> some View {
        modifier(WiltedScaledSquare(base: base))
    }
}

public extension View {
    /// `.font(WiltedTheme.font(role))` that honours the reader's chosen scale.
    /// Every typographic site in both apps goes through this rather than
    /// setting a font directly, so there is one place the scale can miss.
    func wiltedFont(_ role: WiltedTheme.TypographyRole) -> some View {
        modifier(WiltedFontModifier(role: role))
    }

    /// Body text the reader may choose to see in OpenDyslexic: transcript
    /// prose, cue text, and Notebook excerpts and notes. It composes the app
    /// scale with Dynamic Type once, and with the default `.system` choice it
    /// draws exactly what `wiltedFont(.body)` drew before this existed.
    func wiltedReadingFont() -> some View {
        modifier(WiltedReadingFontModifier())
    }
}

/// Registers the bundled reading face for this process only.
///
/// macOS does not read `UIAppFonts`, and neither platform should depend on a
/// font installed outside the app. CoreText's `.process` scope makes the face
/// visible to SwiftUI in this app without touching the user's font library.
#if canImport(CoreText)
@MainActor
public enum WiltedReadingFontRegistry {
    /// Registers the bundled OpenDyslexic face, returning whether it can be
    /// resolved afterwards. Safe to call repeatedly; a face already made
    /// available by `UIAppFonts` simply reports success.
    @discardableResult
    public static func registerBundledFont(in bundle: Bundle = .main) -> Bool {
        if bundledFontIsAvailable() { return true }
        if let url = bundledFontURL(in: bundle),
           CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) || bundledFontIsAvailable() {
            return true
        }
        Logger(subsystem: "com.zerodelta.wilted", category: "Typography").warning("Bundled reading font unavailable")
        return false
    }

    public static func bundledFontURL(in bundle: Bundle = .main) -> URL? {
        bundle.url(
            forResource: WiltedTheme.ReadingFont.bundledResourceName,
            withExtension: WiltedTheme.ReadingFont.bundledResourceExtension)
            ?? bundle.url(
                forResource: WiltedTheme.ReadingFont.bundledResourceName,
                withExtension: WiltedTheme.ReadingFont.bundledResourceExtension,
                subdirectory: "Fonts")
    }

    public static func bundledFontIsAvailable() -> Bool {
#if canImport(UIKit)
        UIFont(name: WiltedTheme.ReadingFont.bundledPostScriptName, size: 12) != nil
#elseif canImport(AppKit)
        NSFont(name: WiltedTheme.ReadingFont.bundledPostScriptName, size: 12) != nil
#else
        false
#endif
    }
}
#endif

#if canImport(AppKit)
public extension View {
    /// Marks a text action with the native link color and a persistent underline.
    /// A wrapped label keeps leading alignment: a macOS button centers its
    /// label's lines by default, which set wrapped titles apart from the
    /// left-aligned text beneath them.
    func wiltedTextLink() -> some View {
        self
            .buttonStyle(.link)
            .underline()
            .multilineTextAlignment(.leading)
    }
}
#endif

extension Color {
    /// Creates an opaque sRGB color from a six-digit RGB value.
    public init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}
