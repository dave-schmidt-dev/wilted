import Foundation
import Observation
import WiltedProducer

/// The transcript name-and-spelling correction's slice of the Providers card:
/// its on/off switch and its own model and thinking level per provider, read
/// from the provider chosen for ad finding. The controls show the resolved
/// values, so an OpenCode provider with nothing saved corrects with DeepSeek
/// V4.1 Flash at Low and every other provider with its ad-finding model and
/// level. Edits through this model change only the correction's own stored
/// choices: never the ad-finding model or level, the remembered provider
/// check, or any episode's preparation state.
@MainActor @Observable
final class WiltedMacTranscriptCorrectionSettings {

    /// Draft text for a typed correction model id. Switching provider resets
    /// the draft to that provider's saved correction model, like the
    /// ad-finding section's typed field; the cache itself stays unobserved
    /// because the reset happens while a view is being evaluated.
    var typedModel: String {
        get {
            _ = revision
            let provider = providers.provider
            if draftProvider != provider {
                draftProvider = provider
                draftText = correction.modelID(for: provider) ?? ""
            }
            return draftText
        }
        set {
            draftText = newValue
            revision += 1
        }
    }

    private(set) var typedModelMessage: String?
    private(set) var levelMessage: String?

    /// Bumped by every change made through this model, so views reading the
    /// stored preferences redraw: those stores are not observable themselves.
    private var revision = 0

    @ObservationIgnored private var draftText = ""
    @ObservationIgnored private var draftProvider: AdLabellerProvider?

    init(preferences: UserDefaults, providers: WiltedMacProviderSettings) {
        self.preferences = preferences
        self.providers = providers
        self.draftProvider = providers.provider
        self.draftText = correction.modelID(for: providers.provider) ?? ""
    }

    private let preferences: UserDefaults
    private let providers: WiltedMacProviderSettings

    private var correction: TranscriptCorrectionPreferences {
        TranscriptCorrectionPreferences(preferences: preferences)
    }

    private var labeller: AdLabellerPreferences {
        AdLabellerPreferences(preferences: preferences)
    }

    private var provider: AdLabellerProvider {
        providers.provider
    }

    // MARK: - Switch

    /// Whether corrections run at all. A missing value reads true, like the Producer side.
    var isEnabled: Bool {
        get { _ = revision; return correction.isEnabled }
        set {
            guard newValue != correction.isEnabled else { return }
            correction.isEnabled = newValue
            revision += 1
        }
    }

    // MARK: - Model

    var modelChoices: [AdLabellerModelCatalog.ModelInfo] {
        AdLabellerModelCatalog.modelsByProvider[provider] ?? []
    }

    /// Whether the chosen provider's model id is typed in rather than picked.
    var usesTypedModel: Bool { modelChoices.isEmpty }

    /// The resolved correction model, or an empty string when none is known yet.
    var model: String {
        _ = revision
        return correction.resolved(adLabeller: labeller)?.modelID ?? ""
    }

    /// Saves the correction model for the chosen provider and moves a saved
    /// level the new model does not support to a supported one, by the same
    /// rule `resolved` follows.
    func setModel(_ newModel: String) {
        let trimmed = newModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        correction.setModelID(trimmed, for: provider)
        if let saved = correction.level(for: provider),
           let levels = TranscriptCorrectionPreferences.supportedLevels(of: trimmed, for: provider),
           !levels.contains(saved),
           let resolved = correction.resolved(adLabeller: labeller) {
            correction.setLevel(resolved.level, for: provider)
        }
        typedModel = trimmed
        typedModelMessage = nil
        levelMessage = nil
        revision += 1
    }

    /// Saves the typed draft as the chosen provider's correction model.
    func saveTypedModel() {
        let trimmed = typedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            typedModelMessage = "Enter a model id first."
            return
        }
        typedModelMessage = nil
        setModel(trimmed)
    }

    // MARK: - Thinking Level

    /// The levels the resolved model supports; a typed model id offers the
    /// same three the ad-finding section offers.
    var levelChoices: [String] {
        TranscriptCorrectionPreferences.supportedLevels(of: model, for: provider) ?? ["low", "medium", "high"]
    }

    /// The resolved correction level, or the saved one while no model is known yet.
    var level: String {
        _ = revision
        if let resolved = correction.resolved(adLabeller: labeller) { return resolved.level }
        return correction.level(for: provider) ?? labeller.level(for: provider)
    }

    func setLevel(_ newLevel: String) {
        guard levelChoices.contains(newLevel) else {
            levelMessage = "This model does not support that thinking level."
            return
        }
        levelMessage = nil
        guard newLevel != level else { return }
        correction.setLevel(newLevel, for: provider)
        revision += 1
    }

    /// The same level labels the ad-finding section shows.
    func levelLabel(_ level: String) -> String {
        WiltedMacProviderSettings.levelLabel(level)
    }
}
