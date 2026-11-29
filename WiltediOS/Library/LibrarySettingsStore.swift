import Combine
import Foundation
import WiltedLibrary

/// What the player needs from Settings: the speed a new item starts at and both skip lengths.
struct LibraryPlaybackPreferences: Equatable, Sendable {
    var defaultSpeed: Double
    var skipBackSeconds: Int
    var skipForwardSeconds: Int
    /// Start the next episode on the phone when one finishes.
    var autoPlayNext = true
}

/// The phone's own preferences, backed by `UserDefaults` and clamped on every read and write so a
/// stale or hand-edited value can never reach the player. These are per-device choices; nothing
/// here syncs, and none of it is library state (W-INV-005 is about the Mac's records).
@MainActor
final class LibrarySettingsStore: ObservableObject {
    nonisolated static let defaultSpeed = 1.25
    /// Whole-second lengths that have a matching `gobackward.N` / `goforward.N` SF Symbol.
    nonisolated static let skipOptions = [5, 10, 15, 30, 45, 60, 75, 90]
    /// The player's own defaults, so an untouched Settings changes nothing.
    nonisolated static let defaultSkipBack = 15
    nonisolated static let defaultSkipForward = 30

    nonisolated static let textScaleKey = "wilted.appearance.textScale"
    nonisolated static let readingFontKey = "wilted.appearance.readingFont"
    nonisolated static let contrastKey = "wilted.appearance.contrast"
    nonisolated static let speedKey = "wilted.library.defaultSpeed"
    nonisolated static let skipBackKey = "wilted.library.skipBackSeconds"
    nonisolated static let skipForwardKey = "wilted.library.skipForwardSeconds"
    nonisolated static let autoPlayNextKey = "wilted.library.autoPlayNext"
    nonisolated static let listSortKey = "wilted.library.listSort"
    nonisolated static let listGroupKey = "wilted.library.listGroup"
    nonisolated static let directDownloadsKey = "wilted.library.directDownloads"
    nonisolated static let directDownloadsOnboardingShownKey = "wilted.library.directDownloadsOnboardingShown"

    @Published var textScale: WiltedTheme.TextScale {
        didSet { if textScale != oldValue { defaults.set(textScale.rawValue, forKey: Self.textScaleKey) } }
    }
    /// Which face draws transcript and Notebook reading text. The platform
    /// font unless the listener chooses the bundled OpenDyslexic face.
    @Published var readingFont: WiltedTheme.ReadingFont {
        didSet { if readingFont != oldValue { defaults.set(readingFont.rawValue, forKey: Self.readingFontKey) } }
    }
    /// System follows the phone's Increase Contrast setting; Higher asks for
    /// the stronger palette regardless. The default changes nothing.
    @Published var contrast: WiltedTheme.Contrast {
        didSet { if contrast != oldValue { defaults.set(contrast.rawValue, forKey: Self.contrastKey) } }
    }
    @Published var defaultSpeed: Double {
        didSet {
            let clamped = Self.clampSpeed(defaultSpeed)
            if clamped != defaultSpeed { defaultSpeed = clamped; return }
            if clamped != oldValue { defaults.set(clamped, forKey: Self.speedKey) }
        }
    }
    @Published var skipBackSeconds: Int {
        didSet {
            let snapped = Self.snapSkip(skipBackSeconds, fallback: Self.defaultSkipBack)
            if snapped != skipBackSeconds { skipBackSeconds = snapped; return }
            if snapped != oldValue { defaults.set(snapped, forKey: Self.skipBackKey) }
        }
    }
    @Published var skipForwardSeconds: Int {
        didSet {
            let snapped = Self.snapSkip(skipForwardSeconds, fallback: Self.defaultSkipForward)
            if snapped != skipForwardSeconds { skipForwardSeconds = snapped; return }
            if snapped != oldValue { defaults.set(snapped, forKey: Self.skipForwardKey) }
        }
    }

    /// On unless switched off: a finished episode is followed by the next one in the play order.
    @Published var autoPlayNext: Bool {
        didSet { if autoPlayNext != oldValue { defaults.set(autoPlayNext, forKey: Self.autoPlayNextKey) } }
    }

    /// On unless switched off: audio comes straight from the Mac over the local network when the Mac is
    /// near, with iCloud as the fallback. Off stops all local-network use, browsing included.
    @Published var directDownloads: Bool {
        didSet { if directDownloads != oldValue { defaults.set(directDownloads, forKey: Self.directDownloadsKey) } }
    }

    /// Whether the one-time direct-download onboarding step has been shown.
    @Published var directDownloadsOnboardingShown: Bool {
        didSet { if directDownloadsOnboardingShown != oldValue { defaults.set(directDownloadsOnboardingShown, forKey: Self.directDownloadsOnboardingShownKey) } }
    }

    /// How the Larder list is sorted and grouped. In Mac order, playback, auto-continue, CarPlay and
    /// Siri follow the Mac's order; other sort options are display only. An unknown stored value reads
    /// as the play order / no grouping.
    @Published var listSort: LibrarySortOption {
        didSet { if listSort != oldValue { defaults.set(listSort.rawValue, forKey: Self.listSortKey) } }
    }
    @Published var listGroup: LibraryGroupOption {
        didSet { if listGroup != oldValue { defaults.set(listGroup.rawValue, forKey: Self.listGroupKey) } }
    }

    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        textScale = Self.loadTextScale(from: defaults)
        readingFont = Self.loadReadingFont(from: defaults)
        contrast = Self.loadContrast(from: defaults)
        defaultSpeed = defaults.object(forKey: Self.speedKey) is NSNumber
            ? Self.clampSpeed(defaults.double(forKey: Self.speedKey)) : Self.defaultSpeed
        skipBackSeconds = Self.snapSkip(defaults.object(forKey: Self.skipBackKey) as? Int, fallback: Self.defaultSkipBack)
        skipForwardSeconds = Self.snapSkip(defaults.object(forKey: Self.skipForwardKey) as? Int, fallback: Self.defaultSkipForward)
        autoPlayNext = defaults.object(forKey: Self.autoPlayNextKey) as? Bool ?? true
        directDownloads = Self.directDownloadsEnabled(in: defaults)
        directDownloadsOnboardingShown = Self.directDownloadsOnboardingShown(in: defaults)
        listSort = LibrarySortOption.stored(defaults.string(forKey: Self.listSortKey))
        listGroup = LibraryGroupOption.stored(defaults.string(forKey: Self.listGroupKey))
    }

    var playback: LibraryPlaybackPreferences {
        LibraryPlaybackPreferences(
            defaultSpeed: defaultSpeed, skipBackSeconds: skipBackSeconds, skipForwardSeconds: skipForwardSeconds,
            autoPlayNext: autoPlayNext)
    }

    /// The direct-download switch as stored; on when never set. The library model reads it through this at
    /// the moment a download starts, so a change takes effect on the next download.
    nonisolated static func directDownloadsEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: directDownloadsKey) as? Bool ?? true
    }

    /// Whether the direct downloads onboarding step has been shown in `defaults`.
    nonisolated static func directDownloadsOnboardingShown(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: directDownloadsOnboardingShownKey)
    }

    /// Marks the direct downloads onboarding step as shown in `defaults`.
    nonisolated static func recordDirectDownloadsOnboardingShown(in defaults: UserDefaults) {
        defaults.set(true, forKey: directDownloadsOnboardingShownKey)
    }

    /// True when the direct downloads onboarding step needs to be shown.
    var needsDirectDownloadsOnboarding: Bool {
        !directDownloadsOnboardingShown
    }

    /// The nearest speed in `PlaybackSpeeds`; a non-finite value falls back to the default.
    nonisolated static func clampSpeed(_ value: Double) -> Double {
        PlaybackSpeeds.nearest(value, fallback: defaultSpeed)
    }

    /// `value` when it is an offered length, otherwise the nearest offered one; `fallback` when unset.
    nonisolated static func snapSkip(_ value: Int?, fallback: Int) -> Int {
        guard let value else { return fallback }
        return skipOptions.min { abs($0 - value) < abs($1 - value) } ?? fallback
    }

    /// The Mac defaults to a larger scale because it has no Dynamic Type; the phone keeps the
    /// system's own sizing until asked, and an unreadable stored value falls back to that.
    nonisolated static func loadTextScale(from defaults: UserDefaults) -> WiltedTheme.TextScale {
        defaults.string(forKey: textScaleKey).flatMap(WiltedTheme.TextScale.init(rawValue:)) ?? .standard
    }

    /// An unreadable stored face keeps the platform font rather than guessing.
    nonisolated static func loadReadingFont(from defaults: UserDefaults) -> WiltedTheme.ReadingFont {
        defaults.string(forKey: readingFontKey).flatMap(WiltedTheme.ReadingFont.init(rawValue:)) ?? .system
    }

    /// An unreadable stored choice follows the platform rather than guessing.
    nonisolated static func loadContrast(from defaults: UserDefaults) -> WiltedTheme.Contrast {
        defaults.string(forKey: contrastKey).flatMap(WiltedTheme.Contrast.init(rawValue:)) ?? .system
    }
}
