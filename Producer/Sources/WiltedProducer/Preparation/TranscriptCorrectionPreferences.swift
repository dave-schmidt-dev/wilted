import CoreFoundation
import Foundation

/// The owner's choices for the transcript name-and-spelling correction, held in
/// `UserDefaults` beside the ad labeller's. Every key starts with
/// `wilted.transcriptCorrection.`.
///
/// Correction binds its own destination (`local`, a specific cloud `provider`,
/// or `unavailable`) and its own enabled state, independent of the active
/// ad-finding provider and switch. Legacy `enabled` is always written `false`
/// so older builds read disabled on rollback instead of routing to ad finding.
// `UserDefaults` is documented as thread-safe but is not annotated `Sendable`.
public struct TranscriptCorrectionPreferences: @unchecked Sendable {
    public enum Destination: Equatable, Sendable, Hashable {
        case local
        case provider(AdLabellerProvider)
        case unavailable
    }

    public static let keyPrefix = "wilted.transcriptCorrection."
    /// What an OpenCode provider corrects with when nothing valid is saved.
    public static let defaultOpenCodeModelID = "deepseek-v4.1-flash"
    public static let defaultOpenCodeLevel = "low"

    static let legacyEnabledKey = keyPrefix + "enabled"
    static let modernEnabledKey = keyPrefix + "independentEnabled"
    static let destinationKey = keyPrefix + "destination"
    static let approvedDestinationKey = keyPrefix + "approvedDestination"
    static let migratedKey = keyPrefix + "destinationMigrated"
    static let providerModelKeyPrefix = keyPrefix + "providerModel."
    static let providerLevelKeyPrefix = keyPrefix + "providerLevel."

    private static let localDestinationRawValue = "local"
    private static let unavailableDestinationRawValue = "unavailable"
    private static let accessLock = NSLock()

    /// The cloud provider, model and level one correction runs with.
    public struct Resolved: Equatable, Sendable {
        public let provider: AdLabellerProvider
        public let modelID: String
        public let level: String

        public init(provider: AdLabellerProvider, modelID: String, level: String) {
            self.provider = provider
            self.modelID = modelID
            self.level = level
        }
    }

    public let preferences: UserDefaults

    public init(preferences: UserDefaults) {
        self.preferences = preferences
    }

    /// The bound correction destination. Missing, unknown or malformed raw
    /// values read as `.unavailable` and never resolve to a cloud provider.
    public var destination: Destination {
        get { Self.accessLock.withLock { destinationUnlocked() } }
        nonmutating set {
            Self.accessLock.withLock {
                // Fail-closed write order: disable rollback first, revoke the prior
                // approval, then store the new destination.
                preferences.set(false, forKey: Self.legacyEnabledKey)
                let newRaw = Self.rawValue(for: newValue)
                let approved = preferences.object(forKey: Self.approvedDestinationKey) as? String
                if newRaw == nil || approved != newRaw {
                    preferences.set(false, forKey: Self.modernEnabledKey)
                    preferences.removeObject(forKey: Self.approvedDestinationKey)
                }
                preferences.set(true, forKey: Self.migratedKey)
                preferences.set(newRaw ?? Self.unavailableDestinationRawValue, forKey: Self.destinationKey)
            }
        }
    }

    /// Whether `destination` reads as `.unavailable` because a non-empty unknown
    /// or non-string raw value is stored, rather than because nothing was chosen yet.
    public var hasUnsupportedSavedDestination: Bool {
        Self.accessLock.withLock { hasUnsupportedSavedDestinationUnlocked() }
    }

    /// Whether corrections run on the bound destination. Fresh, unmigrated,
    /// malformed or unapproved destinations read `false`.
    public var isEnabled: Bool {
        get { Self.accessLock.withLock { isEnabledUnlocked(for: destinationUnlocked()) } }
        nonmutating set {
            Self.accessLock.withLock {
                preferences.set(false, forKey: Self.legacyEnabledKey)
                preferences.set(true, forKey: Self.migratedKey)
                preferences.set(false, forKey: Self.modernEnabledKey)
                preferences.removeObject(forKey: Self.approvedDestinationKey)
                guard newValue else { return }
                let destination = destinationUnlocked()
                guard let currentRaw = Self.rawValue(for: destination) else { return }
                if case .provider(let provider) = destination,
                   pinConfigurationUnlocked(
                    for: provider, adLabeller: AdLabellerPreferences(preferences: preferences)
                   ) == nil {
                    return
                }
                preferences.set(currentRaw, forKey: Self.approvedDestinationKey)
                preferences.set(true, forKey: Self.modernEnabledKey)
            }
        }
    }

    /// Pins an authorized legacy OpenCode setup at most once before any ad-provider
    /// edit or preparation, preserving explicit off and writing legacy `enabled=false`
    /// so older builds stay disabled on rollback.
    public func migrateLegacyOpenCodeIfNeeded() {
        Self.accessLock.withLock { migrateLegacyOpenCodeIfNeededUnlocked() }
    }

    private func migrateLegacyOpenCodeIfNeededUnlocked() {
        if preferences.object(forKey: Self.migratedKey) != nil
            || preferences.object(forKey: Self.destinationKey) != nil
            || preferences.object(forKey: Self.modernEnabledKey) != nil
            || preferences.object(forKey: Self.approvedDestinationKey) != nil {
            preferences.set(false, forKey: Self.legacyEnabledKey)
            if Self.strictBool(forKey: Self.migratedKey, in: preferences) != true {
                preferences.set(false, forKey: Self.modernEnabledKey)
                preferences.removeObject(forKey: Self.approvedDestinationKey)
                preferences.set(true, forKey: Self.migratedKey)
            }
            return
        }

        let legacyEnabled: Bool?
        if preferences.object(forKey: Self.legacyEnabledKey) == nil {
            legacyEnabled = nil
        } else if let parsed = Self.strictBool(forKey: Self.legacyEnabledKey, in: preferences) {
            legacyEnabled = parsed
        } else {
            closeLegacyMigrationWithoutRoute()
            return
        }

        guard let migratedProvider = legacyAuthorizedOpenCodeProvider(legacyEnabled: legacyEnabled) else {
            closeLegacyMigrationWithoutRoute()
            return
        }

        let shouldEnable = legacyEnabled ?? true
        preferences.set(false, forKey: Self.legacyEnabledKey)
        preferences.set(false, forKey: Self.modernEnabledKey)
        preferences.removeObject(forKey: Self.approvedDestinationKey)
        preferences.set(migratedProvider.rawValue, forKey: Self.destinationKey)
        preferences.set(true, forKey: Self.migratedKey)
        if shouldEnable,
           pinConfigurationUnlocked(
            for: migratedProvider, adLabeller: AdLabellerPreferences(preferences: preferences)
           ) != nil {
            preferences.set(migratedProvider.rawValue, forKey: Self.approvedDestinationKey)
            preferences.set(true, forKey: Self.modernEnabledKey)
        }
    }

    /// The saved correction model for `provider`, or nil when none is saved.
    public func modelID(for provider: AdLabellerProvider) -> String? {
        Self.accessLock.withLock {
            Self.strictString(forKey: Self.providerModelKeyPrefix + provider.rawValue, in: preferences)
        }
    }

    /// Saves the correction model for `provider`; nil removes the override, while
    /// a blank string records an empty override so typed-model providers do not
    /// silently fall back to ad finding.
    public func setModelID(_ modelID: String?, for provider: AdLabellerProvider) {
        Self.accessLock.withLock {
            let key = Self.providerModelKeyPrefix + provider.rawValue
            guard let modelID else {
                preferences.removeObject(forKey: key)
                return
            }
            let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            preferences.set(trimmed, forKey: key)
        }
    }

    /// The saved correction level for `provider`, or nil when none is saved.
    public func level(for provider: AdLabellerProvider) -> String? {
        Self.accessLock.withLock {
            Self.strictString(forKey: Self.providerLevelKeyPrefix + provider.rawValue, in: preferences)
        }
    }

    /// Saves the correction level for `provider`; nil or blank clears it.
    public func setLevel(_ level: String?, for provider: AdLabellerProvider) {
        Self.accessLock.withLock {
            let key = Self.providerLevelKeyPrefix + provider.rawValue
            if let value = Self.nonEmpty(level) {
                preferences.set(value, forKey: key)
            } else {
                preferences.removeObject(forKey: key)
            }
        }
    }

    /// Resolves the model and thinking level `provider` would use, regardless of
    /// whether correction is currently enabled, so Settings and Producer share
    /// one resolution rule even while correction is switched off.
    public func resolvedConfiguration(
        for provider: AdLabellerProvider,
        adLabeller: AdLabellerPreferences
    ) -> Resolved? {
        Self.accessLock.withLock { resolvedConfigurationUnlocked(for: provider, adLabeller: adLabeller) }
    }

    private func resolvedConfigurationUnlocked(
        for provider: AdLabellerProvider,
        adLabeller: AdLabellerPreferences
    ) -> Resolved? {
        let openCode = provider == .opencodeGoKey || provider == .openCodeCLI
        let catalog = AdLabellerModelCatalog.modelsByProvider[provider] ?? []
        let rawLabellerModel = Self.strictString(
            forKey: AdLabellerPreferences.providerModelKeyPrefix + provider.rawValue,
            in: preferences
        )
        let defaultModel: String
        if openCode {
            defaultModel = Self.defaultOpenCodeModelID
        } else if !catalog.isEmpty {
            let candidate = adLabeller.modelID(for: provider)
            defaultModel = Self.isValid(model: candidate, for: provider) ? candidate : (catalog.first?.id ?? "")
        } else {
            defaultModel = rawLabellerModel ?? ""
        }

        let modelKey = Self.providerModelKeyPrefix + provider.rawValue
        let model: String
        if preferences.object(forKey: modelKey) == nil,
           isEnabledUnlocked(for: .provider(provider)), destinationUnlocked() == .provider(provider) {
            return nil
        }
        if preferences.object(forKey: modelKey) != nil {
            guard let saved = Self.strictString(forKey: modelKey, in: preferences),
                  Self.isValid(model: saved, for: provider) else { return nil }
            model = saved
        } else {
            model = defaultModel
        }
        guard !model.isEmpty else { return nil }

        let defaultLevel: String
        if openCode {
            defaultLevel = Self.defaultOpenCodeLevel
        } else if !catalog.isEmpty {
            defaultLevel = adLabeller.level(for: provider)
        } else {
            defaultLevel = Self.strictString(
                forKey: AdLabellerPreferences.providerLevelKeyPrefix + provider.rawValue,
                in: preferences
            ) ?? Self.defaultOpenCodeLevel
        }
        let levels = Self.supportedLevels(of: model, for: provider)
        let levelKey = Self.providerLevelKeyPrefix + provider.rawValue
        let savedLevel = Self.strictString(forKey: levelKey, in: preferences)
        let chosen: String
        if let saved = savedLevel, levels?.contains(saved) ?? true {
            chosen = saved
        } else if preferences.object(forKey: levelKey) != nil, levels == nil {
            chosen = ["low", "medium", "high"].contains(defaultLevel) ? defaultLevel : Self.defaultOpenCodeLevel
        } else if levels?.contains(defaultLevel) ?? true, !defaultLevel.isEmpty {
            chosen = defaultLevel
        } else {
            chosen = levels?.first ?? Self.defaultOpenCodeLevel
        }
        return Resolved(provider: provider, modelID: model, level: chosen)
    }

    /// Pins the displayed provider model and level when the owner confirms a cloud destination.
    @discardableResult
    public func pinConfiguration(
        for provider: AdLabellerProvider,
        adLabeller: AdLabellerPreferences
    ) -> Resolved? {
        Self.accessLock.withLock { pinConfigurationUnlocked(for: provider, adLabeller: adLabeller) }
    }

    private func pinConfigurationUnlocked(
        for provider: AdLabellerProvider,
        adLabeller: AdLabellerPreferences
    ) -> Resolved? {
        let modelKey = Self.providerModelKeyPrefix + provider.rawValue
        let levelKey = Self.providerLevelKeyPrefix + provider.rawValue
        guard let resolved = resolvedConfigurationUnlocked(for: provider, adLabeller: adLabeller) else {
            if preferences.object(forKey: modelKey) == nil {
                preferences.set("", forKey: modelKey)
            }
            if preferences.object(forKey: levelKey) == nil {
                preferences.set(Self.defaultOpenCodeLevel, forKey: levelKey)
            }
            return nil
        }

        if preferences.object(forKey: modelKey) == nil {
            preferences.set(resolved.modelID, forKey: modelKey)
        }
        if Self.strictString(forKey: levelKey, in: preferences) != resolved.level {
            preferences.set(resolved.level, forKey: levelKey)
        }
        return resolved
    }

    /// Only an approved cloud route with a pinned model can launch a correction.
    public func resolved(adLabeller: AdLabellerPreferences) -> Resolved? {
        Self.accessLock.withLock {
            let destination = destinationUnlocked()
            guard isEnabledUnlocked(for: destination), case .provider(let provider) = destination,
                  preferences.object(forKey: Self.providerModelKeyPrefix + provider.rawValue) != nil else {
                return nil
            }
            return resolvedConfigurationUnlocked(for: provider, adLabeller: adLabeller)
        }
    }

    /// Whether a catalog model is valid for `provider`, or non-empty for a typed-model provider.
    public static func isValid(model: String, for provider: AdLabellerProvider) -> Bool {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let catalog = AdLabellerModelCatalog.modelsByProvider[provider] ?? []
        return catalog.isEmpty || catalog.contains { $0.id == trimmed }
    }

    /// The levels a catalog model supports; nil for a model the catalog does not
    /// list, which accepts any level. Settings screens use this to offer choices.
    public static func supportedLevels(of model: String, for provider: AdLabellerProvider) -> [String]? {
        AdLabellerModelCatalog.modelsByProvider[provider]?.first { $0.id == model }?.supportedLevels
    }

    // MARK: - Private Helpers

    private func destinationUnlocked() -> Destination {
        guard let raw = preferences.object(forKey: Self.destinationKey) as? String else { return .unavailable }
        if raw == Self.localDestinationRawValue { return .local }
        if let provider = AdLabellerProvider(rawValue: raw) { return .provider(provider) }
        return .unavailable
    }

    private func isEnabledUnlocked(for destination: Destination) -> Bool {
        guard Self.strictBool(forKey: Self.modernEnabledKey, in: preferences) == true,
              let approved = preferences.object(forKey: Self.approvedDestinationKey) as? String,
              let currentRaw = Self.rawValue(for: destination) else { return false }
        return approved == currentRaw
    }

    private func hasUnsupportedSavedDestinationUnlocked() -> Bool {
        guard let object = preferences.object(forKey: Self.destinationKey) else { return false }
        guard let raw = object as? String else { return true }
        if raw == Self.localDestinationRawValue || raw == Self.unavailableDestinationRawValue { return false }
        return AdLabellerProvider(rawValue: raw) == nil
    }

    private func closeLegacyMigrationWithoutRoute() {
        preferences.set(false, forKey: Self.legacyEnabledKey)
        preferences.set(false, forKey: Self.modernEnabledKey)
        preferences.removeObject(forKey: Self.approvedDestinationKey)
        preferences.set(true, forKey: Self.migratedKey)
    }

    private func legacyAuthorizedOpenCodeProvider(legacyEnabled: Bool?) -> AdLabellerProvider? {
        if let rawProviderObject = preferences.object(forKey: AdLabellerPreferences.providerKey) {
            guard let rawProvider = rawProviderObject as? String,
                  let parsed = AdLabellerProvider(rawValue: rawProvider) else {
                return nil
            }
            switch parsed {
            case .openCodeCLI, .opencodeGoKey:
                return parsed
            default:
                return nil
            }
        }

        if preferences.object(forKey: AdLabellerPreferences.useOpenCodeCLIKey) != nil {
            guard let usesCLI = Self.strictBool(forKey: AdLabellerPreferences.useOpenCodeCLIKey, in: preferences) else {
                return nil
            }
            if usesCLI {
                return .openCodeCLI
            }
        }

        guard legacyEnabled == true, hasClearHistoricalOpenCodeGoConfiguration() else {
            return nil
        }
        return .opencodeGoKey
    }

    private func hasClearHistoricalOpenCodeGoConfiguration() -> Bool {
        let stringKeys = [
            Self.providerModelKeyPrefix + AdLabellerProvider.opencodeGoKey.rawValue,
            Self.providerLevelKeyPrefix + AdLabellerProvider.opencodeGoKey.rawValue,
            AdLabellerPreferences.providerModelKeyPrefix + AdLabellerProvider.opencodeGoKey.rawValue,
            AdLabellerPreferences.providerLevelKeyPrefix + AdLabellerProvider.opencodeGoKey.rawValue,
            AdLabellerPreferences.modelKey,
            AdLabellerPreferences.levelKey,
        ]
        if stringKeys.contains(where: { Self.strictString(forKey: $0, in: preferences) != nil }) {
            return true
        }
        if let rawGeneration = preferences.object(
            forKey: AdLabellerPreferences.providerKeyGenerationKeyPrefix + AdLabellerProvider.opencodeGoKey.rawValue
        ) as? NSNumber,
           CFGetTypeID(rawGeneration) == CFNumberGetTypeID(),
           rawGeneration.intValue > 0 {
            return true
        }
        if Self.strictBool(forKey: AdLabellerPreferences.enabledKey, in: preferences) == true {
            return true
        }
        if let confirmed = preferences.object(forKey: AdLabellerPreferences.confirmedKey) as? [String],
           confirmed.contains(where: { Self.nonEmpty($0) != nil }) {
            return true
        }
        return false
    }

    private static func rawValue(for destination: Destination) -> String? {
        switch destination {
        case .local: return localDestinationRawValue
        case .provider(let provider): return provider.rawValue
        case .unavailable: return nil
        }
    }

    private static func strictBool(forKey key: String, in preferences: UserDefaults) -> Bool? {
        guard let value = preferences.object(forKey: key),
              CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else {
            return nil
        }
        return value as? Bool
    }

    private static func strictString(forKey key: String, in preferences: UserDefaults) -> String? {
        guard let raw = preferences.object(forKey: key) as? String else { return nil }
        return nonEmpty(raw)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
