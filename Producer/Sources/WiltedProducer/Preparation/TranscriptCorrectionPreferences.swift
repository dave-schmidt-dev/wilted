import Foundation

/// The owner's choices for the transcript name-and-spelling correction, held in
/// `UserDefaults` beside the ad labeller's. Every key starts with
/// `wilted.transcriptCorrection.`.
///
/// The correction has no provider of its own: it runs on the provider chosen for
/// ad finding. It does have its own model and thinking level per provider, so a
/// provider can use one model to find ads and another to correct names.
// `UserDefaults` is documented as thread-safe but is not annotated `Sendable`.
public struct TranscriptCorrectionPreferences: @unchecked Sendable {
    public static let keyPrefix = "wilted.transcriptCorrection."
    /// What an OpenCode provider corrects with when nothing valid is saved.
    public static let defaultOpenCodeModelID = "deepseek-v4.1-flash"
    public static let defaultOpenCodeLevel = "low"

    static let enabledKey = keyPrefix + "enabled"
    static let providerModelKeyPrefix = keyPrefix + "providerModel."
    static let providerLevelKeyPrefix = keyPrefix + "providerLevel."

    /// The provider, model and level one correction runs with.
    public struct Resolved: Equatable, Sendable {
        public let provider: AdLabellerProvider
        public let modelID: String
        public let level: String
    }

    public let preferences: UserDefaults

    public init(preferences: UserDefaults) {
        self.preferences = preferences
    }

    /// Whether corrections run at all. A missing value reads true.
    public var isEnabled: Bool {
        get { preferences.object(forKey: Self.enabledKey) == nil ? true : preferences.bool(forKey: Self.enabledKey) }
        nonmutating set { preferences.set(newValue, forKey: Self.enabledKey) }
    }

    /// The saved correction model for `provider`, or nil when none is saved.
    public func modelID(for provider: AdLabellerProvider) -> String? {
        Self.nonEmpty(preferences.string(forKey: Self.providerModelKeyPrefix + provider.rawValue))
    }

    /// Saves the correction model for `provider`; nil or blank clears it.
    public func setModelID(_ modelID: String?, for provider: AdLabellerProvider) {
        Self.store(modelID, forKey: Self.providerModelKeyPrefix + provider.rawValue, in: preferences)
    }

    /// The saved correction level for `provider`, or nil when none is saved.
    public func level(for provider: AdLabellerProvider) -> String? {
        Self.nonEmpty(preferences.string(forKey: Self.providerLevelKeyPrefix + provider.rawValue))
    }

    /// Saves the correction level for `provider`; nil or blank clears it.
    public func setLevel(_ level: String?, for provider: AdLabellerProvider) {
        Self.store(level, forKey: Self.providerLevelKeyPrefix + provider.rawValue, in: preferences)
    }

    /// What a correction runs with, or nil when corrections are switched off.
    ///
    /// The provider is the one chosen for ad finding. The model is the saved
    /// correction model when it is valid for that provider (listed in its
    /// catalog, or any non-empty id for a provider whose models are typed in),
    /// else the default: `deepseek-v4.1-flash` on the OpenCode providers, the
    /// provider's own ad-finding model on every other. The level is the saved
    /// correction level when it is valid for the resolved model, else the
    /// default level (`low` on OpenCode, the ad-finding level elsewhere) when
    /// that is valid for it, else the model's first supported level. Nil too when
    /// no model is known (a typed-model provider with none typed).
    public func resolved(adLabeller: AdLabellerPreferences) -> Resolved? {
        guard isEnabled else { return nil }
        let provider = adLabeller.provider
        let openCode = provider == .opencodeGoKey || provider == .openCodeCLI
        let defaultModel = openCode ? Self.defaultOpenCodeModelID : adLabeller.modelID(for: provider)
        let defaultLevel = openCode ? Self.defaultOpenCodeLevel : adLabeller.level(for: provider)
        let model = modelID(for: provider).flatMap { Self.isValid(model: $0, for: provider) ? $0 : nil } ?? defaultModel
        guard !model.isEmpty else { return nil }
        let levels = Self.supportedLevels(of: model, for: provider)
        let chosen: String
        if let saved = level(for: provider), levels?.contains(saved) ?? true {
            chosen = saved
        } else if levels?.contains(defaultLevel) ?? true, !defaultLevel.isEmpty {
            chosen = defaultLevel
        } else {
            chosen = levels?.first ?? Self.defaultOpenCodeLevel
        }
        return Resolved(provider: provider, modelID: model, level: chosen)
    }

    private static func isValid(model: String, for provider: AdLabellerProvider) -> Bool {
        let catalog = AdLabellerModelCatalog.modelsByProvider[provider] ?? []
        return catalog.isEmpty || catalog.contains { $0.id == model }
    }

    /// The levels a catalog model supports; nil for a model the catalog does not
    /// list, which accepts any level. Settings screens use this to offer choices.
    public static func supportedLevels(of model: String, for provider: AdLabellerProvider) -> [String]? {
        AdLabellerModelCatalog.modelsByProvider[provider]?.first { $0.id == model }?.supportedLevels
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private static func store(_ value: String?, forKey key: String, in preferences: UserDefaults) {
        if let value = nonEmpty(value) { preferences.set(value, forKey: key) } else { preferences.removeObject(forKey: key) }
    }
}
