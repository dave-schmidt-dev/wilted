import Darwin
import Foundation
import Observation
import WiltedProducer

/// The transcript name-and-spelling correction card's model: its independent
/// destination (`This Mac (Gemma 4 E4B)` or a specific cloud provider), its
/// on/off switch, explicit cloud consent before a cloud route begins or changes,
/// per-provider model and thinking level, and narrow readiness checks that stay
/// independent of ad-finding provider checks and counters.
@MainActor @Observable
final class WiltedMacTranscriptCorrectionSettings {
    enum DestinationChoice: Equatable, Hashable, Sendable {
        case unconfigured, unsupported, local, provider(AdLabellerProvider)
    }

    enum LocalModelAvailability: Equatable, Sendable {
        case checking, available, missing
    }

    static let localDisplayName = "This Mac (Gemma 4 E4B)"
    static let commandLineProviders: [AdLabellerProvider] = [.openCodeCLI, .claudeCodeCLI, .codexCLI]
    /// Providers Wilted refuses to send transcripts to because they cannot be limited to text only.
    static func isWithheld(_ provider: AdLabellerProvider) -> Bool { provider == .codexCLI }
    static let keyProviders: [AdLabellerProvider] = [.opencodeGoKey, .openRouterKey, .openAIKey, .anthropicKey]

    /// Draft text for a typed correction model id. Switching correction provider
    /// resets the draft to that provider's resolved or saved correction model.
    var typedModel: String {
        get {
            _ = revision
            guard let provider = selectedProvider else { return "" }
            if draftProvider != provider {
                draftProvider = provider
                draftText = initialTypedDraft(for: provider)
            }
            return draftText
        }
        set {
            draftProvider = selectedProvider
            draftText = newValue
            revision += 1
        }
    }

    private(set) var switchMessage: String?
    private(set) var typedModelMessage: String?
    private(set) var levelMessage: String?
    private(set) var localModelAvailability: LocalModelAvailability
    private(set) var isConfirmingCloudDestination = false
    private(set) var pendingCloudProvider: AdLabellerProvider?

    private var revision = 0
    private var enablesOnCloudConfirm = false
    private var sessionApprovedProvider: AdLabellerProvider?
    private var localCheckGeneration: UInt64 = 0

    @ObservationIgnored private var draftText = ""
    @ObservationIgnored private var draftProvider: AdLabellerProvider?

    private let preferences: UserDefaults
    private let providers: WiltedMacProviderSettings
    private let localModelProbe: @Sendable () async -> Bool
    private let isCloudTranscriptionProvider: @MainActor () -> Bool
    private let hasGoogleAIConsentProvider: @MainActor () -> Bool

    init(
        preferences: UserDefaults,
        providers: WiltedMacProviderSettings,
        localModelProbe: (@Sendable () async -> Bool)? = nil,
        initialLocalModelAvailability: LocalModelAvailability = .checking,
        isCloudTranscription: (@MainActor () -> Bool)? = nil,
        hasGoogleAIConsent: (@MainActor () -> Bool)? = nil
    ) {
        self.preferences = preferences
        self.providers = providers
        let useFixtureProbe = WiltedMacModel.hostsTests
        let defaultProbe: @Sendable () async -> Bool = {
            useFixtureProbe || Self.defaultLocalModelExists()
        }
        self.localModelProbe = localModelProbe ?? defaultProbe
        self.localModelAvailability = initialLocalModelAvailability
        self.isCloudTranscriptionProvider = isCloudTranscription ?? {
            WiltedMacModel.loadAutomationSettings(from: preferences).transcriptionModel.isCloud
        }
        self.hasGoogleAIConsentProvider = hasGoogleAIConsent ?? {
            WiltedGoogleAIConsent.isSaved(in: preferences)
        }
        let currentCorrection = TranscriptCorrectionPreferences(preferences: preferences)
        let currentLabeller = AdLabellerPreferences(preferences: preferences)
        if case .provider(let provider) = currentCorrection.destination {
            self.draftProvider = provider
            self.draftText = Self.initialTypedDraft(
                for: provider, preferences: preferences, correction: currentCorrection, labeller: currentLabeller
            )
        }
    }

    private var correction: TranscriptCorrectionPreferences { TranscriptCorrectionPreferences(preferences: preferences) }
    private var labeller: AdLabellerPreferences { AdLabellerPreferences(preferences: preferences) }

    // MARK: - Destination & Switch

    var destination: TranscriptCorrectionPreferences.Destination { _ = revision; return correction.destination }
    var hasUnsupportedSavedDestination: Bool { _ = revision; return correction.hasUnsupportedSavedDestination }

    var destinationChoice: DestinationChoice {
        _ = revision
        switch correction.destination {
        case .local: return .local
        case .provider(let provider): return .provider(provider)
        case .unavailable: return correction.hasUnsupportedSavedDestination ? .unsupported : .unconfigured
        }
    }

    var selectedProvider: AdLabellerProvider? {
        if case .provider(let provider) = destination { return provider }
        return nil
    }

    var showsCloudModelControls: Bool { selectedProvider != nil }

    var isEnabled: Bool {
        get { _ = revision; return correction.isEnabled }
        set { setEnabled(newValue) }
    }

    func setEnabled(_ on: Bool) {
        guard !isConfirmingCloudDestination else { return }
        switchMessage = nil
        guard on else {
            sessionApprovedProvider = nil
            if correction.isEnabled { correction.isEnabled = false }
            revision += 1
            return
        }
        switch correction.destination {
        case .unavailable:
            switchMessage = correction.hasUnsupportedSavedDestination
                ? "The saved correction destination is not supported. Choose This Mac or a provider first."
                : "Choose This Mac or a provider first."
            revision += 1
        case .local:
            correction.isEnabled = true
            revision += 1
        case .provider(let provider):
            guard !Self.isWithheld(provider) else {
                switchMessage = LabellerCommandLineRefusal.toolsNotDisableableSentence
                revision += 1
                return
            }
            guard correction.resolvedConfiguration(for: provider, adLabeller: labeller) != nil else {
                switchMessage = "Choose and save a valid model before enabling correction."
                revision += 1
                return
            }
            guard !correction.isEnabled else { return }
            if sessionApprovedProvider == provider {
                correction.isEnabled = true
            } else {
                pendingCloudProvider = provider
                enablesOnCloudConfirm = true
                isConfirmingCloudDestination = true
            }
            revision += 1
        }
    }

    func selectDestinationChoice(_ choice: DestinationChoice) {
        switch choice {
        case .local: selectDestination(.local)
        case .provider(let provider): selectDestination(.provider(provider))
        case .unconfigured, .unsupported: break
        }
    }

    func selectDestination(_ newDestination: TranscriptCorrectionPreferences.Destination) {
        switchMessage = nil
        switch newDestination {
        case .unavailable:
            clearPendingConfirmation()
            sessionApprovedProvider = nil
            correction.destination = .unavailable
            resetDraftAndMessages()
            revision += 1
        case .local:
            clearPendingConfirmation()
            sessionApprovedProvider = nil
            if correction.destination != .local {
                let wasEnabled = correction.isEnabled
                localCheckGeneration &+= 1
                localModelAvailability = .checking
                correction.destination = .local
                if wasEnabled { correction.isEnabled = true }
            }
            resetDraftAndMessages()
            revision += 1
        case .provider(let provider):
            guard !Self.isWithheld(provider) else {
                switchMessage = LabellerCommandLineRefusal.toolsNotDisableableSentence
                revision += 1
                return
            }
            guard correction.destination != .provider(provider) else { return }
            pendingCloudProvider = provider
            enablesOnCloudConfirm = correction.isEnabled
            isConfirmingCloudDestination = true
            revision += 1
        }
    }

    func confirmCloudDestination() {
        guard isConfirmingCloudDestination, let provider = pendingCloudProvider else { return }
        let shouldEnable = enablesOnCloudConfirm
        clearPendingConfirmation()
        switchMessage = nil
        typedModelMessage = nil
        levelMessage = nil
        if correction.destination != .provider(provider) {
            correction.destination = .provider(provider)
            draftProvider = provider
            draftText = initialTypedDraft(for: provider)
        }
        let pinned = correction.pinConfiguration(for: provider, adLabeller: labeller)
        if shouldEnable, pinned == nil {
            correction.isEnabled = false
            switchMessage = "Choose and save a valid model before enabling correction."
            sessionApprovedProvider = nil
        } else if shouldEnable {
            correction.isEnabled = true
            sessionApprovedProvider = nil
        } else {
            sessionApprovedProvider = provider
        }
        revision += 1
    }

    func cancelCloudDestination() {
        guard isConfirmingCloudDestination else { return }
        clearPendingConfirmation()
        revision += 1
    }

    private func clearPendingConfirmation() {
        isConfirmingCloudDestination = false
        pendingCloudProvider = nil
        enablesOnCloudConfirm = false
    }

    private func resetDraftAndMessages() {
        draftProvider = nil
        draftText = ""
        typedModelMessage = nil
        levelMessage = nil
    }

    // MARK: - Local Gemma Availability

    func refreshLocalModelAvailability() async {
        localCheckGeneration &+= 1
        let generation = localCheckGeneration
        localModelAvailability = .checking
        let probe = localModelProbe
        let available = await probe()
        guard generation == localCheckGeneration else { return }
        localModelAvailability = available ? .available : .missing
    }

    nonisolated static func defaultLocalModelExists(
        modelURL: URL = TranscriptSummaryService.Configuration.resolved().modelURL
    ) -> Bool {
        let standardized = modelURL.resolvingSymlinksInPath().standardizedFileURL
        return standardized.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            var status = stat()
            guard Darwin.lstat(path, &status) == 0 else { return false }
            return (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) && status.st_size > 0
        }
    }

    // MARK: - Model

    var modelChoices: [AdLabellerModelCatalog.ModelInfo] {
        guard let provider = selectedProvider else { return [] }
        return AdLabellerModelCatalog.modelsByProvider[provider] ?? []
    }

    /// Whether the chosen cloud provider's model id is typed in rather than picked.
    var usesTypedModel: Bool {
        guard selectedProvider != nil else { return false }
        return modelChoices.isEmpty
    }

    /// The resolved correction model for the chosen cloud provider, or empty when local/unavailable/unset.
    var model: String {
        _ = revision
        guard let provider = selectedProvider else { return "" }
        return correction.resolvedConfiguration(for: provider, adLabeller: labeller)?.modelID ?? ""
    }

    /// Saves the correction model for the chosen cloud provider and moves a saved
    /// level the new model does not support to a supported one.
    func setModel(_ newModel: String) {
        guard let provider = selectedProvider else { return }
        let trimmed = newModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            typedModelMessage = "Enter a model id first."
            revision += 1
            return
        }
        if !modelChoices.isEmpty, !modelChoices.contains(where: { $0.id == trimmed }) {
            typedModelMessage = "This provider does not offer that model."
            revision += 1
            return
        }
        correction.setModelID(trimmed, for: provider)
        if let saved = correction.level(for: provider),
           let levels = TranscriptCorrectionPreferences.supportedLevels(of: trimmed, for: provider),
           !levels.contains(saved),
           let resolved = correction.resolvedConfiguration(for: provider, adLabeller: labeller) {
            correction.setLevel(resolved.level, for: provider)
        }
        draftProvider = provider
        draftText = trimmed
        typedModelMessage = nil
        levelMessage = nil
        revision += 1
    }

    /// Saves the typed draft as the chosen cloud provider's correction model.
    func saveTypedModel() {
        guard selectedProvider != nil else { return }
        let trimmed = typedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            typedModelMessage = "Enter a model id first."
            revision += 1
            return
        }
        setModel(trimmed)
    }

    // MARK: - Thinking Level

    var levelChoices: [String] {
        guard let provider = selectedProvider, !model.isEmpty else { return [] }
        return TranscriptCorrectionPreferences.supportedLevels(of: model, for: provider)
            ?? ["low", "medium", "high"]
    }

    var level: String {
        _ = revision
        guard let provider = selectedProvider, !model.isEmpty else { return "" }
        return correction.resolvedConfiguration(for: provider, adLabeller: labeller)?.level ?? ""
    }

    func setLevel(_ newLevel: String) {
        guard let provider = selectedProvider else { return }
        guard levelChoices.contains(newLevel) else {
            levelMessage = "This model does not support that thinking level."
            revision += 1
            return
        }
        levelMessage = nil
        guard newLevel != level else {
            revision += 1
            return
        }
        correction.setLevel(newLevel, for: provider)
        revision += 1
    }

    func levelLabel(_ level: String) -> String {
        WiltedMacProviderSettings.levelLabel(level)
    }

    // MARK: - Readiness & Disclosures

    var readinessText: String {
        _ = revision
        switch destination {
        case .unavailable:
            if hasUnsupportedSavedDestination {
                return "Unavailable on this Mac because the saved destination is not recognized."
            }
            return "No destination selected yet. Choose This Mac (Gemma 4 E4B) or a cloud provider."
        case .local:
            switch localModelAvailability {
            case .checking:
                return "Checking for Gemma 4 E4B on this Mac…"
            case .available:
                return "Gemma 4 E4B is available on this Mac."
            case .missing:
                return "Unavailable because Gemma 4 E4B was not found on this Mac. Local correction requires this model and Wilted does not download it."
            }
        case .provider(let provider):
            if Self.isWithheld(provider) {
                return "Unavailable. " + LabellerCommandLineRefusal.toolsNotDisableableSentence
            }
            if model.isEmpty {
                return usesTypedModel
                    ? "Unavailable for \(provider.displayName) until you enter and save a model id."
                    : "Choose a model from the list to resume correction."
            }
            if provider.requiresSavedKey {
                if !providers.hasSavedKey(for: provider) {
                    return "Unavailable because no key is saved for \(provider.displayName) in Ad finding services."
                }
                return "Key saved and model selected for \(provider.displayName). Not verified for transcript correction."
            }
            return "Model selected for \(provider.displayName). Command-line sign-in is not verified here."
        }
    }

    var isReadinessDegraded: Bool {
        _ = revision
        switch destination {
        case .unavailable:
            return hasUnsupportedSavedDestination
        case .local:
            return localModelAvailability == .missing
        case .provider(let provider):
            if Self.isWithheld(provider) { return true }
            if model.isEmpty { return true }
            if provider.requiresSavedKey && !providers.hasSavedKey(for: provider) { return true }
            return false
        }
    }

    var unsupportedValueWarning: String? {
        _ = revision
        if hasUnsupportedSavedDestination {
            return "The saved correction destination is not supported in this version of Wilted. Correction stays off until you choose This Mac or a provider."
        }
        guard let provider = selectedProvider else { return nil }
        let modelKey = TranscriptCorrectionPreferences.keyPrefix + "providerModel." + provider.rawValue
        if preferences.object(forKey: modelKey) != nil {
            let validSaved = correction.modelID(for: provider).map {
                TranscriptCorrectionPreferences.isValid(model: $0, for: provider)
            } ?? false
            if !validSaved {
                if usesTypedModel {
                    return "The saved model id for \(provider.displayName) is missing or invalid. Enter and save a model id."
                }
                return "The saved model for \(provider.displayName) is not supported. Choose a model from the list."
            }
        }
        let levelKey = TranscriptCorrectionPreferences.keyPrefix + "providerLevel." + provider.rawValue
        if preferences.object(forKey: levelKey) != nil {
            let validSaved = correction.level(for: provider).map { levelChoices.contains($0) } ?? false
            if !validSaved {
                return "The saved thinking level for \(provider.displayName) is not supported, so Wilted uses \(levelLabel(level))."
            }
        }
        return nil
    }

    var offStatusText: String? {
        _ = revision
        guard !isEnabled else { return nil }
        return "Correction is off. Future preparations keep transcript names and spellings unchanged."
    }

    var localDisclosureText: String? {
        guard destination == .local else { return nil }
        return "Corrections stay on this Mac. Wilted does not download Gemma. If the model is missing or reaches the 4-minute maximum, Wilted skips correction. The next transcription may need to reload the speech model."
    }

    var cloudDisclosureText: String? {
        guard isEnabled, let provider = selectedProvider else { return nil }
        if isCloudTranscriptionProvider() {
            if hasGoogleAIConsentProvider() {
                return "Episodes Google downloads send two requests to Google's Gemini; episodes already on this Mac send two requests to \(provider.displayName), each with the episode title, up to 4,000 characters of show notes, and timed transcript. This applies to every show, even when ad finding is off or a show is excluded from ad finding. These requests are outside the daily ad-finding limit. Your provider may bill for them. Falling back to original audio sends no extra pair."
            }
            return "Episodes already on this Mac send two requests to \(provider.displayName) with the episode title, up to 4,000 characters of show notes, and timed transcript. Episodes Google downloads are not corrected until you allow Google's Gemini in Listening \u{2192} Preparing. This applies to every show, even when ad finding is off or a show is excluded from ad finding. These requests are outside the daily ad-finding limit. Your provider may bill for them. Falling back to original audio sends no extra pair."
        }
        return "Each eligible preparation or Prepare Again sends two requests to \(provider.displayName) with the episode title, up to 4,000 characters of show notes, and timed transcript. This applies to every show, even when ad finding is off or a show is excluded from ad finding. These requests are outside the daily ad-finding limit. Your provider may bill for them. Falling back to original audio sends no extra pair."
    }

    /// Plain-words note naming both services while Google Cloud transcription
    /// is on and `cloudDisclosureText` is not already shown. Nil with On this Mac.
    var googleCloudServicesNote: String? {
        _ = revision
        guard isCloudTranscriptionProvider(), cloudDisclosureText == nil else { return nil }
        switch destination {
        case .provider(let provider):
            if hasGoogleAIConsentProvider() {
                return "When this is on, Google's Gemini corrects spelling for episodes Google downloads (two charged requests per episode). \(provider.displayName) is used for episodes already on this Mac."
            }
            return "When this is on, Google's Gemini corrects spelling for episodes Google downloads once you allow it in Listening \u{2192} Preparing (two charged requests per episode). \(provider.displayName) is used for episodes already on this Mac."
        case .local:
            return "When this is on, \(Self.localDisplayName) corrects episodes from Google on this Mac, not on Google's Gemini."
        case .unavailable:
            return "With Transcription on Google Cloud, choosing a cloud provider uses Google's Gemini for episodes Google downloads and the chosen provider for episodes already on this Mac."
        }
    }

    var confirmationTitle: String {
        guard let provider = pendingCloudProvider else { return "" }
        return correction.isEnabled ? "Switch transcript correction to \(provider.displayName)?" : "Use \(provider.displayName) for transcript correction?"
    }

    var confirmationActionTitle: String {
        guard let provider = pendingCloudProvider else { return "Confirm" }
        return correction.isEnabled ? "Switch to \(provider.displayName)" : (enablesOnCloudConfirm ? "Enable with \(provider.displayName)" : "Choose \(provider.displayName)")
    }

    var confirmationParagraphs: [String] {
        guard let provider = pendingCloudProvider else { return [] }
        return [
            "Each eligible preparation or Prepare Again sends two requests to \(provider.displayName) with the episode title, up to 4,000 characters of show notes, and timed transcript.",
            "This applies to every show, even when ad finding is off or a show is excluded from ad finding. These requests are outside the daily ad-finding limit.",
            "Falling back to original audio does not send another pair. Your provider may bill for these requests.",
        ]
    }

    private func initialTypedDraft(for provider: AdLabellerProvider) -> String {
        Self.initialTypedDraft(for: provider, preferences: preferences, correction: correction, labeller: labeller)
    }

    private static func initialTypedDraft(
        for provider: AdLabellerProvider,
        preferences: UserDefaults,
        correction: TranscriptCorrectionPreferences,
        labeller: AdLabellerPreferences
    ) -> String {
        let modelKey = TranscriptCorrectionPreferences.keyPrefix + "providerModel." + provider.rawValue
        if preferences.object(forKey: modelKey) != nil {
            return correction.modelID(for: provider) ?? ""
        }
        return correction.resolvedConfiguration(for: provider, adLabeller: labeller)?.modelID ?? ""
    }
}

extension WiltedMacModel {
    static func bootstrapTranscriptCorrectionPreferences(
        _ preferences: UserDefaults,
        hostsTests: Bool = WiltedMacModel.hostsTests
    ) {
        guard !(hostsTests && preferences === UserDefaults.standard) else { return }
        TranscriptCorrectionPreferences(preferences: preferences).migrateLegacyOpenCodeIfNeeded()
    }

    func makeTranscriptCorrectionSettings(
        localModelProbe: (@Sendable () async -> Bool)? = nil,
        initialLocalModelAvailability: WiltedMacTranscriptCorrectionSettings.LocalModelAvailability = .checking
    ) -> WiltedMacTranscriptCorrectionSettings {
        let useFixtureProbe = fixtureMode || Self.hostsTests
        let defaultProbe: @Sendable () async -> Bool = {
            useFixtureProbe || WiltedMacTranscriptCorrectionSettings.defaultLocalModelExists()
        }
        let probe = localModelProbe ?? defaultProbe
        return WiltedMacTranscriptCorrectionSettings(
            preferences: preferences,
            providers: providers,
            localModelProbe: probe,
            initialLocalModelAvailability: initialLocalModelAvailability,
            isCloudTranscription: { [weak self] in self?.automationSettings.transcriptionModel.isCloud ?? false },
            hasGoogleAIConsent: { [weak self] in self?.hasGoogleAIConsent ?? false }
        )
    }
}
