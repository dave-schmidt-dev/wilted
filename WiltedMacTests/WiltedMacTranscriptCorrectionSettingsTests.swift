import Foundation
import XCTest
import WiltedProducer
@testable import WiltedMac

/// The transcript name-and-spelling correction's Providers-card controls: its
/// switch and its own model and thinking level per provider, resolved against
/// the provider chosen for ad finding, without touching the ad-finding
/// choices or the remembered provider check.
@MainActor
final class WiltedMacTranscriptCorrectionSettingsTests: XCTestCase {

    /// An isolated defaults suite (`WiltedMacTestPreferences` removes it when the
    /// case ends) with a real provider-settings object over it, so the
    /// correction view model reads the chosen provider the way the card does.
    private func makeCorrection()
        -> (correction: WiltedMacTranscriptCorrectionSettings, settings: WiltedMacProviderSettings, preferences: UserDefaults) {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let labeller = AdLabellerPreferences(preferences: preferences)
        let keyStore = ActiveProviderKeyStore.inMemory(preferences: labeller)
        let settings = WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { _ in .ready }
        )
        let correction = WiltedMacTranscriptCorrectionSettings(preferences: preferences, providers: settings)
        return (correction, settings, preferences)
    }

    // MARK: - Defaults

    func testFreshOpenCodeProviderShowsDeepSeekFlashAtLow() {
        let (correction, settings, _) = makeCorrection()

        XCTAssertEqual(settings.provider, .opencodeGoKey)
        XCTAssertTrue(correction.isEnabled)
        XCTAssertFalse(correction.usesTypedModel)
        XCTAssertEqual(correction.model, "deepseek-v4.1-flash")
        XCTAssertEqual(correction.level, "low")
        XCTAssertEqual(correction.modelChoices.map(\.id), ["deepseek-v4.1-flash", "deepseek-v4-pro"])
        XCTAssertEqual(correction.levelChoices, ["default", "low", "high", "max"])
        XCTAssertEqual(correction.levelLabel(correction.level), "Low")

        // The OpenCode default ignores whatever ad finding uses.
        settings.setModel("deepseek-v4-pro")
        settings.setLevel("max")
        XCTAssertEqual(correction.model, "deepseek-v4.1-flash")
        XCTAssertEqual(correction.level, "low")
    }

    func testAnotherProviderDefaultsToItsAdFindingModelAndLevel() {
        let (correction, settings, _) = makeCorrection()

        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(correction.model, "claude-sonnet-5-5")
        XCTAssertEqual(correction.level, "low")
        settings.setModel("claude-opus-5-5")
        settings.setLevel("xhigh")
        XCTAssertEqual(correction.model, "claude-opus-5-5")
        XCTAssertEqual(correction.level, "xhigh")
    }

    // MARK: - Per-Provider Saving

    func testSavingModelAndLevelPerProviderAndSwitchingBetweenThem() {
        let (correction, settings, preferences) = makeCorrection()

        correction.setModel("deepseek-v4-pro")
        correction.setLevel("max")
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerModel.opencodeGoKey"), "deepseek-v4-pro")
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerLevel.opencodeGoKey"), "max")

        // Switching provider shows that provider's own correction values.
        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(correction.model, "claude-sonnet-5-5")
        XCTAssertEqual(correction.level, "low")
        correction.setModel("claude-opus-5-5")
        correction.setLevel("xhigh")

        settings.setProvider(.opencodeGoKey)
        XCTAssertEqual(correction.model, "deepseek-v4-pro")
        XCTAssertEqual(correction.level, "max")
        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(correction.model, "claude-opus-5-5")
        XCTAssertEqual(correction.level, "xhigh")
    }

    func testUnsupportedSavedLevelMovesWhenModelChanges() {
        let (correction, settings, preferences) = makeCorrection()

        // The ad-finding level is the fallback: haiku supports it, so "max" moves to it.
        settings.setProvider(.claudeCodeCLI)
        settings.setLevel("high")
        correction.setLevel("max")
        XCTAssertEqual(correction.level, "max")
        correction.setModel("claude-haiku-5-5")
        XCTAssertEqual(correction.model, "claude-haiku-5-5")
        XCTAssertEqual(correction.level, "high")
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerLevel.claudeCodeCLI"), "high")

        // When the ad-finding level is unsupported too, the model's first supported level is used.
        settings.setProvider(.anthropicKey)
        settings.setModel("claude-opus-5-5")
        settings.setLevel("xhigh")
        correction.setLevel("max")
        correction.setModel("claude-haiku-5-5")
        XCTAssertEqual(correction.level, "low")
    }

    func testLevelChoicesFollowTheResolvedModelAndRefuseUnsupportedLevels() {
        let (correction, settings, _) = makeCorrection()

        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(correction.levelChoices, ["low", "medium", "high", "xhigh", "max"])
        correction.setModel("claude-haiku-5-5")
        XCTAssertEqual(correction.levelChoices, ["low", "medium", "high"])

        correction.setLevel("xhigh")
        XCTAssertEqual(correction.level, "low", "an unsupported level must not save")
        XCTAssertEqual(correction.levelMessage, "This model does not support that thinking level.")
        correction.setLevel("high")
        XCTAssertNil(correction.levelMessage)
        XCTAssertEqual(correction.level, "high")
    }

    // MARK: - Typed Model Providers

    func testTypedModelProviderShowsTheTypedFieldAndKeepsEachProviderDraft() {
        let (correction, settings, preferences) = makeCorrection()

        settings.setProvider(.openAIKey)
        XCTAssertTrue(correction.usesTypedModel)
        XCTAssertEqual(correction.modelChoices.count, 0)
        XCTAssertEqual(correction.model, "")
        XCTAssertEqual(correction.level, "low")
        XCTAssertEqual(correction.levelChoices, ["low", "medium", "high"])
        XCTAssertEqual(correction.typedModel, "")

        // Blank is refused.
        correction.typedModel = "   \n "
        correction.saveTypedModel()
        XCTAssertEqual(correction.typedModelMessage, "Enter a model id first.")
        XCTAssertEqual(correction.model, "")

        correction.typedModel = "  gpt-4o-mini  "
        correction.saveTypedModel()
        XCTAssertNil(correction.typedModelMessage)
        XCTAssertEqual(correction.model, "gpt-4o-mini")
        XCTAssertEqual(correction.typedModel, "gpt-4o-mini")
        correction.setLevel("medium")
        XCTAssertEqual(correction.level, "medium")
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerModel.openAIKey"), "gpt-4o-mini")

        // The draft follows the provider: OpenRouter starts empty, OpenAI keeps its own.
        settings.setProvider(.openRouterKey)
        XCTAssertEqual(correction.typedModel, "")
        correction.typedModel = "vendor/model"
        correction.saveTypedModel()
        XCTAssertEqual(correction.model, "vendor/model")
        settings.setProvider(.openAIKey)
        XCTAssertEqual(correction.typedModel, "gpt-4o-mini")
        XCTAssertEqual(correction.model, "gpt-4o-mini")
        XCTAssertEqual(correction.level, "medium")
        settings.setProvider(.openRouterKey)
        XCTAssertEqual(correction.model, "vendor/model")
    }

    // MARK: - The Toggle

    func testTheTogglePersistsAcrossInstances() {
        let (correction, _, preferences) = makeCorrection()

        XCTAssertTrue(correction.isEnabled)
        correction.isEnabled = false
        XCTAssertEqual(preferences.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool, false)

        let labeller = AdLabellerPreferences(preferences: preferences)
        let reopened = WiltedMacTranscriptCorrectionSettings(
            preferences: preferences,
            providers: WiltedMacProviderSettings(
                preferences: preferences,
                keyStore: ActiveProviderKeyStore.inMemory(preferences: labeller),
                check: { _ in .ready }
            )
        )
        XCTAssertFalse(reopened.isEnabled)
        reopened.isEnabled = true
        XCTAssertTrue(reopened.isEnabled)
        XCTAssertEqual(preferences.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool, true)
    }

    // MARK: - Ad Finding and the Remembered Check Stay Untouched

    func testCorrectionEditsLeaveAdFindingChoicesAndTheRememberedCheckAlone() async {
        let (correction, settings, preferences) = makeCorrection()

        settings.setProvider(.openCodeCLI)
        settings.setModel("deepseek-v4-pro")
        settings.setLevel("high")
        await settings.check(.openCodeCLI)
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openCodeCLI })?.status, "Ready")
        let readiness = preferences.data(forKey: "wilted.providerReadiness.v1.openCodeCLI")
        XCTAssertNotNil(readiness)
        let readinessLine = settings.readinessLine

        correction.isEnabled = false
        correction.isEnabled = true
        correction.setModel("deepseek-v4.1-flash")
        correction.setLevel("max")

        XCTAssertEqual(settings.model, "deepseek-v4-pro")
        XCTAssertEqual(settings.level, "high")
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openCodeCLI })?.status, "Ready")
        XCTAssertEqual(preferences.data(forKey: "wilted.providerReadiness.v1.openCodeCLI"), readiness)
        XCTAssertEqual(settings.readinessLine, readinessLine)
    }
}
