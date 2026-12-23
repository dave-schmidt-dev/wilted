import Foundation
import SwiftUI
import XCTest
import WiltedProducer
@testable import WiltedMac

/// The transcript name-and-spelling correction's standalone Settings card and
/// view model: independent local and cloud choices, explicit cloud confirmation,
/// narrow readiness independent of ad-finding checks, legacy OpenCode bootstrap
/// isolation, and per-provider model/level persistence.
@MainActor
final class WiltedMacTranscriptCorrectionSettingsTests: XCTestCase {

    private func makeCorrection(
        preferences: UserDefaults = WiltedMacTestPreferences.ephemeral(),
        initialKeys: [AdLabellerProvider: String] = [:],
        localModelProbe: (@Sendable () async -> Bool)? = { true },
        initialLocalModelAvailability: WiltedMacTranscriptCorrectionSettings.LocalModelAvailability = .available
    ) -> (
        correction: WiltedMacTranscriptCorrectionSettings,
        settings: WiltedMacProviderSettings,
        preferences: UserDefaults
    ) {
        let labeller = AdLabellerPreferences(preferences: preferences)
        let keyStore = ActiveProviderKeyStore.inMemory(preferences: labeller, initialKeys: initialKeys)
        let settings = WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { _ in .ready },
            makeKeySender: { _, _ in WiltedMacFixtureProviderCheckSender() }
        )
        let correction = WiltedMacTranscriptCorrectionSettings(
            preferences: preferences,
            providers: settings,
            localModelProbe: localModelProbe,
            initialLocalModelAvailability: initialLocalModelAvailability
        )
        return (correction, settings, preferences)
    }

    private func approveCloudProvider(
        _ provider: AdLabellerProvider,
        on correction: WiltedMacTranscriptCorrectionSettings
    ) {
        correction.selectDestination(.provider(provider))
        XCTAssertTrue(correction.isConfirmingCloudDestination)
        XCTAssertEqual(correction.pendingCloudProvider, provider)
        correction.confirmCloudDestination()
        XCTAssertFalse(correction.isConfirmingCloudDestination)
    }

    // MARK: - Fresh Setup & Independence From Ad Finding

    func testFreshSetupStartsOffAndAdProviderOrKeyChangesNeverActivateOrMoveCorrection() {
        let (correction, settings, preferences) = makeCorrection()

        XCTAssertFalse(correction.isEnabled)
        XCTAssertEqual(correction.destination, .unavailable)
        XCTAssertEqual(correction.destinationChoice, .unconfigured)
        XCTAssertFalse(correction.showsCloudModelControls)
        XCTAssertEqual(correction.model, "")
        XCTAssertNil(TranscriptCorrectionPreferences(preferences: preferences)
            .resolved(adLabeller: AdLabellerPreferences(preferences: preferences)))

        // Turning on without choosing a destination is refused cleanly.
        correction.setEnabled(true)
        XCTAssertFalse(correction.isEnabled)
        XCTAssertEqual(correction.switchMessage, "Choose This Mac or a provider first.")

        // Selecting an ad-finding provider or saving a key never enables or moves correction.
        settings.setProvider(.anthropicKey)
        settings.saveKey("synthetic-anthropic-key", for: .anthropicKey)
        XCTAssertFalse(correction.isEnabled)
        XCTAssertEqual(correction.destination, .unavailable)
    }

    func testOpenCodeProviderShowsDeepSeekFlashAtLowAndIgnoresAdFindingEdits() {
        let (correction, settings, preferences) = makeCorrection()
        approveCloudProvider(.opencodeGoKey, on: correction)
        XCTAssertFalse(correction.isEnabled, "confirming a destination while disabled must not silently turn on sends")
        XCTAssertTrue(correction.showsCloudModelControls, "disabled corrections still show and edit a valid model")

        XCTAssertFalse(correction.usesTypedModel)
        XCTAssertEqual(correction.model, "deepseek-v4.1-flash")
        XCTAssertEqual(correction.level, "low")
        XCTAssertEqual(correction.modelChoices.map(\.id), ["deepseek-v4.1-flash", "deepseek-v4-pro"])
        XCTAssertEqual(correction.levelChoices, ["default", "low", "high", "max"])
        XCTAssertEqual(correction.levelLabel(correction.level), "Low")

        settings.setProvider(.opencodeGoKey)
        settings.setModel("deepseek-v4-pro")
        settings.setLevel("max")
        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(correction.destination, .provider(.opencodeGoKey))
        XCTAssertEqual(correction.model, "deepseek-v4.1-flash")
        XCTAssertEqual(correction.level, "low")

        correction.setEnabled(true)
        XCTAssertTrue(correction.isEnabled)
        XCTAssertEqual(
            TranscriptCorrectionPreferences(preferences: preferences)
                .resolved(adLabeller: AdLabellerPreferences(preferences: preferences)),
            .init(provider: .opencodeGoKey, modelID: "deepseek-v4.1-flash", level: "low")
        )
    }

    func testConfirmedModelAndLevelStayPinnedAfterAdFindingChanges() {
        let (correction, settings, preferences) = makeCorrection()

        settings.setProvider(.claudeCodeCLI)
        settings.setModel("claude-opus-5-5")
        settings.setLevel("xhigh")
        settings.setProvider(.opencodeGoKey)

        approveCloudProvider(.claudeCodeCLI, on: correction)
        correction.setEnabled(true)
        XCTAssertEqual(correction.model, "claude-opus-5-5")
        XCTAssertEqual(correction.level, "xhigh")
        XCTAssertEqual(
            TranscriptCorrectionPreferences(preferences: preferences)
                .resolved(adLabeller: AdLabellerPreferences(preferences: preferences)),
            .init(provider: .claudeCodeCLI, modelID: "claude-opus-5-5", level: "xhigh")
        )

        settings.setProvider(.claudeCodeCLI)
        settings.setModel("claude-sonnet-5-5")
        settings.setLevel("low")
        XCTAssertEqual(correction.model, "claude-opus-5-5")
        XCTAssertEqual(correction.level, "xhigh")
    }

    // MARK: - Cloud Confirmation & Disclosures

    func testCloudConsentPromptDisclosesInputsCadenceBillingAndCancelPreservesOldBinding() throws {
        let (correction, _, preferences) = makeCorrection(
            initialKeys: [.opencodeGoKey: "synthetic-go-key", .anthropicKey: "synthetic-ant-key"]
        )

        // Start on Local enabled, then propose switching to OpenCode Go and cancel.
        correction.selectDestination(.local)
        correction.setEnabled(true)
        XCTAssertEqual(correction.destination, .local)
        XCTAssertTrue(correction.isEnabled)

        correction.selectDestination(.provider(.opencodeGoKey))
        XCTAssertTrue(correction.isConfirmingCloudDestination)
        XCTAssertEqual(correction.destination, .local, "pending confirmation must not mutate saved destination")

        let sheetText = try WiltedMacHeadless.recognizedText(
            WiltedMacTranscriptCorrectionConfirmSheet(correction: correction),
            size: CGSize(width: 520, height: 420)
        ).joined(separator: " ")
        for expected in [
            "OpenCode Go", "title", "4,000 characters", "show notes", "timed transcript",
            "preparation", "Prepare Again", "ad finding is off", "excluded from ad finding",
            "two requests", "daily ad-finding limit", "may bill", "another pair",
        ] {
            XCTAssertTrue(sheetText.localizedCaseInsensitiveContains(expected), "missing '\(expected)' in: \(sheetText)")
        }
        XCTAssertFalse(sheetText.contains(";"), "confirmation copy must avoid semicolons: \(sheetText)")

        correction.cancelCloudDestination()
        XCTAssertFalse(correction.isConfirmingCloudDestination)
        XCTAssertEqual(correction.destination, .local)
        XCTAssertTrue(correction.isEnabled)
        XCTAssertNil(TranscriptCorrectionPreferences(preferences: preferences)
            .resolved(adLabeller: AdLabellerPreferences(preferences: preferences)))

        // Confirm switching to OpenCode Go, then propose switching to Anthropic and cancel.
        correction.selectDestination(.provider(.opencodeGoKey))
        correction.confirmCloudDestination()
        XCTAssertEqual(correction.destination, .provider(.opencodeGoKey))
        XCTAssertTrue(correction.isEnabled)

        correction.selectDestination(.provider(.anthropicKey))
        XCTAssertTrue(correction.isConfirmingCloudDestination)
        correction.cancelCloudDestination()
        XCTAssertEqual(correction.destination, .provider(.opencodeGoKey))
        XCTAssertTrue(correction.isEnabled)

        let cloudCardText = try WiltedMacHeadless.recognizedText(
            WiltedMacTranscriptCorrectionSection(correction: correction),
            size: CGSize(width: 760, height: 480)
        ).joined(separator: " ")
        for expected in [
            "Name and spelling correction", "OpenCode Go", "Key saved and model selected",
            "Not verified", "title", "show notes", "timed transcript",
            "ad finding is off", "excluded from ad finding", "two requests", "may bill", "no extra pair",
        ] {
            XCTAssertTrue(cloudCardText.localizedCaseInsensitiveContains(expected), "missing '\(expected)': \(cloudCardText)")
        }
        XCTAssertFalse(cloudCardText.contains(";"), cloudCardText)
    }

    // MARK: - Local Mode, Progress, Missing Model & Relaunch

    func testLocalModeHidesCloudControlsShowsGemmaStatesAndSurvivesProviderSwitchAndRelaunch() async throws {
        let gate = ProviderSettingsGate()
        gate.arm()
        let probeResult = LockBox(true)
        let preferences = WiltedMacTestPreferences.ephemeral()
        let (correction, settings, _) = makeCorrection(
            preferences: preferences,
            localModelProbe: {
                await gate.pass()
                return probeResult.read()
            },
            initialLocalModelAvailability: .checking
        )

        correction.selectDestination(.local)
        correction.setEnabled(true)
        XCTAssertFalse(correction.showsCloudModelControls)
        XCTAssertEqual(correction.localModelAvailability, .checking)
        XCTAssertTrue(correction.readinessText.contains("Checking for Gemma 4 E4B"))

        let refreshTask = Task { await correction.refreshLocalModelAvailability() }
        await gate.waitForArrival()
        XCTAssertEqual(correction.localModelAvailability, .checking)
        gate.release()
        await refreshTask.value
        XCTAssertEqual(correction.localModelAvailability, .available)
        XCTAssertFalse(correction.isReadinessDegraded)

        let localText = try WiltedMacHeadless.recognizedText(
            WiltedMacTranscriptCorrectionSection(correction: correction),
            size: CGSize(width: 760, height: 480)
        ).joined(separator: " ")
        for expected in [
            "This Mac (Gemma 4 E4B)", "available on this Mac", "does not download",
            "4-minute maximum", "skips correction", "speech model",
        ] {
            XCTAssertTrue(localText.localizedCaseInsensitiveContains(expected), "missing '\(expected)': \(localText)")
        }
        XCTAssertFalse(localText.contains("Thinking level"), localText)
        XCTAssertFalse(localText.contains(";"), localText)

        // Missing local model state + Check again without downloading.
        probeResult.set(false)
        await correction.refreshLocalModelAvailability()
        XCTAssertEqual(correction.localModelAvailability, .missing)
        XCTAssertTrue(correction.isReadinessDegraded)
        XCTAssertTrue(correction.readinessText.contains("Gemma 4 E4B was not found"))
        XCTAssertTrue(correction.readinessText.contains("does not download"))

        // File-existence helper checks regular non-empty file only.
        let tempDir = wiltedTemporaryDirectory("gemma-probe")
        let missingURL = tempDir.appendingPathComponent("missing.gguf")
        XCTAssertFalse(WiltedMacTranscriptCorrectionSettings.defaultLocalModelExists(modelURL: missingURL))
        let syntheticModelURL = tempDir.appendingPathComponent("synthetic.gguf")
        try Data("synthetic".utf8).write(to: syntheticModelURL)
        XCTAssertTrue(WiltedMacTranscriptCorrectionSettings.defaultLocalModelExists(modelURL: syntheticModelURL))

        // Survives ad-provider change and relaunch, and writes legacy enabled=false for rollback.
        settings.setProvider(.anthropicKey)
        let (reopened, _, _) = makeCorrection(preferences: preferences)
        XCTAssertEqual(reopened.destination, .local)
        XCTAssertTrue(reopened.isEnabled)
        XCTAssertFalse(reopened.showsCloudModelControls)
        XCTAssertEqual(preferences.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool, false)
    }

    // MARK: - Per-Provider Saving, Validation & Narrow Readiness

    func testSavingModelAndLevelPerProviderAndSwitchingBetweenThem() {
        let (correction, settings, preferences) = makeCorrection()
        approveCloudProvider(.opencodeGoKey, on: correction)
        correction.setModel("deepseek-v4-pro")
        correction.setLevel("max")
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerModel.opencodeGoKey"), "deepseek-v4-pro")
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerLevel.opencodeGoKey"), "max")

        // Changing ad-finding provider leaves correction's chosen provider untouched.
        settings.setProvider(.openAIKey)
        XCTAssertEqual(correction.destination, .provider(.opencodeGoKey))
        XCTAssertEqual(correction.model, "deepseek-v4-pro")

        approveCloudProvider(.claudeCodeCLI, on: correction)
        XCTAssertEqual(correction.model, "claude-sonnet-5-5")
        XCTAssertEqual(correction.level, "low")
        correction.setModel("claude-opus-5-5")
        correction.setLevel("xhigh")

        approveCloudProvider(.opencodeGoKey, on: correction)
        XCTAssertEqual(correction.model, "deepseek-v4-pro")
        XCTAssertEqual(correction.level, "max")
        approveCloudProvider(.claudeCodeCLI, on: correction)
        XCTAssertEqual(correction.model, "claude-opus-5-5")
        XCTAssertEqual(correction.level, "xhigh")
    }

    func testUnsupportedSavedLevelMovesAndInvalidChoicesAreRefusedWithoutSilentDefault() {
        let (correction, settings, preferences) = makeCorrection()

        settings.setProvider(.claudeCodeCLI)
        settings.setLevel("high")
        approveCloudProvider(.claudeCodeCLI, on: correction)
        XCTAssertEqual(correction.levelChoices, ["low", "medium", "high", "xhigh", "max"])
        correction.setLevel("max")
        correction.setModel("claude-haiku-5-5")
        XCTAssertEqual(correction.model, "claude-haiku-5-5")
        XCTAssertEqual(correction.level, "high")
        XCTAssertEqual(correction.levelChoices, ["low", "medium", "high"])
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerLevel.claudeCodeCLI"), "high")

        // Refuses unsupported level and unsupported or blank model choices.
        correction.setLevel("xhigh")
        XCTAssertEqual(correction.level, "high")
        XCTAssertEqual(correction.levelMessage, "This model does not support that thinking level.")

        correction.setModel("not-in-catalog")
        XCTAssertEqual(correction.model, "claude-haiku-5-5")
        XCTAssertEqual(correction.typedModelMessage, "This provider does not offer that model.")

        correction.setModel("   ")
        XCTAssertEqual(correction.model, "claude-haiku-5-5")
        XCTAssertEqual(correction.typedModelMessage, "Enter a model id first.")

        settings.setProvider(.anthropicKey)
        settings.setModel("claude-opus-5-5")
        settings.setLevel("xhigh")
        approveCloudProvider(.anthropicKey, on: correction)
        correction.setLevel("max")
        correction.setModel("claude-haiku-5-5")
        XCTAssertEqual(correction.level, "low")
    }

    func testTypedModelProviderAndNarrowReadinessStayIndependentOfAdChecks() async {
        let (correction, settings, preferences) = makeCorrection()

        approveCloudProvider(.openAIKey, on: correction)
        XCTAssertTrue(correction.usesTypedModel)
        XCTAssertEqual(correction.modelChoices.count, 0)
        XCTAssertEqual(correction.model, "")
        XCTAssertEqual(correction.typedModel, "")
        XCTAssertTrue(correction.isReadinessDegraded)
        XCTAssertTrue(correction.readinessText.contains("enter and save a model id"))

        correction.typedModel = "   \n "
        correction.saveTypedModel()
        XCTAssertEqual(correction.typedModelMessage, "Enter a model id first.")
        XCTAssertEqual(correction.model, "")

        correction.typedModel = "  gpt-4o-mini  "
        correction.saveTypedModel()
        XCTAssertNil(correction.typedModelMessage)
        XCTAssertEqual(correction.model, "gpt-4o-mini")
        XCTAssertEqual(preferences.string(forKey: "wilted.transcriptCorrection.providerModel.openAIKey"), "gpt-4o-mini")
        XCTAssertTrue(correction.isReadinessDegraded, "still missing saved key")
        XCTAssertTrue(correction.readinessText.contains("no key is saved"))

        // Save key and pass ad-finding Check on a different ad model: correction readiness stays "Not verified".
        settings.setProvider(.openAIKey)
        settings.setModel("gpt-4o")
        settings.saveKey("synthetic-openai-key", for: .openAIKey)
        await settings.check(.openAIKey)
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openAIKey })?.status, "Ready")
        XCTAssertFalse(correction.isReadinessDegraded)
        XCTAssertTrue(correction.readinessText.contains("Key saved and model selected"))
        XCTAssertTrue(correction.readinessText.contains("Not verified"))

        // A later ad-model edit cannot fill a correction model that was blank at confirmation.
        approveCloudProvider(.openRouterKey, on: correction)
        settings.setProvider(.openRouterKey)
        settings.setModel("vendor/later-ad-model")
        XCTAssertEqual(correction.model, "")
        correction.setEnabled(true)
        XCTAssertFalse(correction.isEnabled)
        XCTAssertTrue(correction.switchMessage?.contains("save a valid model") == true)

        // Separate draft per typed-model provider.
        XCTAssertEqual(correction.typedModel, "")
        correction.typedModel = "vendor/model"
        correction.saveTypedModel()
        approveCloudProvider(.openAIKey, on: correction)
        XCTAssertEqual(correction.typedModel, "gpt-4o-mini")
        XCTAssertEqual(correction.model, "gpt-4o-mini")

        // Unsupported raw defaults surface clear warnings and never route to cloud when malformed.
        let invalidModelKey = "wilted.transcriptCorrection.providerModel.opencodeGoKey"
        approveCloudProvider(.opencodeGoKey, on: correction)
        XCTAssertFalse(correction.modelChoices.isEmpty, "the picker must offer a repair path")
        for invalid: Any in ["retired-model", "", "  ", 42] {
            preferences.set(invalid, forKey: invalidModelKey)
            XCTAssertEqual(correction.model, "")
            XCTAssertEqual(correction.level, "")
            XCTAssertTrue(correction.isReadinessDegraded)
            XCTAssertTrue(correction.unsupportedValueWarning?.contains("Choose a model from the list") == true)
        }
        correction.setModel("deepseek-v4-pro")
        XCTAssertEqual(correction.model, "deepseek-v4-pro")
        preferences.set("unknown-destination", forKey: "wilted.transcriptCorrection.destination")
        let (malformedReopened, _, _) = makeCorrection(preferences: preferences)
        XCTAssertEqual(malformedReopened.destinationChoice, .unsupported)
        XCTAssertFalse(malformedReopened.isEnabled)
        XCTAssertNotNil(malformedReopened.unsupportedValueWarning)
    }

    func testTogglePersistsDisabledEditsWorkAndAdCheckStaysUntouched() async {
        let (correction, settings, preferences) = makeCorrection()

        settings.setProvider(.openCodeCLI)
        settings.setModel("deepseek-v4-pro")
        settings.setLevel("high")
        await settings.check(.openCodeCLI)
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openCodeCLI })?.status, "Ready")
        let readiness = preferences.data(forKey: "wilted.providerReadiness.v1.openCodeCLI")
        XCTAssertNotNil(readiness)
        let readinessLine = settings.readinessLine

        approveCloudProvider(.openCodeCLI, on: correction)
        // Edit model and level while disabled.
        XCTAssertFalse(correction.isEnabled)
        correction.setModel("deepseek-v4.1-flash")
        correction.setLevel("max")
        XCTAssertEqual(correction.model, "deepseek-v4.1-flash")
        XCTAssertEqual(correction.level, "max")

        correction.setEnabled(true)
        XCTAssertTrue(correction.isEnabled)
        correction.setEnabled(false)
        XCTAssertFalse(correction.isEnabled)
        XCTAssertEqual(preferences.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool, false)

        let (reopened, _, _) = makeCorrection(preferences: preferences)
        XCTAssertFalse(reopened.isEnabled)
        XCTAssertEqual(reopened.destination, .provider(.openCodeCLI))
        XCTAssertEqual(reopened.model, "deepseek-v4.1-flash")
        XCTAssertEqual(reopened.level, "max")

        // Re-enabling a cloud route after relaunch requires confirmation before cloud sending begins.
        reopened.setEnabled(true)
        XCTAssertTrue(reopened.isConfirmingCloudDestination)
        XCTAssertFalse(reopened.isEnabled)
        reopened.confirmCloudDestination()
        XCTAssertTrue(reopened.isEnabled)

        XCTAssertEqual(settings.model, "deepseek-v4-pro")
        XCTAssertEqual(settings.level, "high")
        XCTAssertEqual(preferences.data(forKey: "wilted.providerReadiness.v1.openCodeCLI"), readiness)
        XCTAssertEqual(settings.readinessLine, readinessLine)
    }

    // MARK: - Mac Model Bootstrap & Host Test Isolation

    func testMacModelBootstrapMigratesIsolatedLegacyOpenCodeBeforeAdChangesAndSkipsHostedStandardDefaults() async {
        // 1. Hosted test process must never write to UserDefaults.standard.
        let standardBefore = UserDefaults.standard.object(forKey: "wilted.transcriptCorrection.destinationMigrated")
            as? NSObject
        WiltedMacModel.bootstrapTranscriptCorrectionPreferences(.standard, hostsTests: true)
        let standardAfter = UserDefaults.standard.object(forKey: "wilted.transcriptCorrection.destinationMigrated")
            as? NSObject
        XCTAssertEqual(standardBefore, standardAfter)

        // 2. Isolated suite with legacy useOpenCodeCLI=true pins openCodeCLI at model init before ad provider moves.
        let cliSuite = WiltedMacTestPreferences.ephemeral()
        cliSuite.set(true, forKey: "wilted.adLabeller.useOpenCodeCLI")
        cliSuite.set("deepseek-v4-pro", forKey: "wilted.transcriptCorrection.providerModel.openCodeCLI")
        let model = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory("correction-bootstrap-cli"),
            preferences: cliSuite
        )
        // Change ad provider before ever instantiating correction settings.
        model.providers.setProvider(.anthropicKey)
        let correction = model.makeTranscriptCorrectionSettings()
        XCTAssertEqual(correction.destination, .provider(.openCodeCLI))
        XCTAssertTrue(correction.isEnabled)
        XCTAssertEqual(correction.model, "deepseek-v4-pro")
        XCTAssertEqual(cliSuite.object(forKey: "wilted.transcriptCorrection.enabled") as? Bool, false)
        await model.close()

        // 3. Isolated suite with malformed .provider + useOpenCodeCLI=true stays unavailable and off.
        let malformedSuite = WiltedMacTestPreferences.ephemeral()
        malformedSuite.set("corrupt-provider", forKey: "wilted.adLabeller.provider")
        malformedSuite.set(true, forKey: "wilted.adLabeller.useOpenCodeCLI")
        let malformedModel = WiltedMacModel(
            arguments: [],
            stateDirectoryOverride: wiltedTemporaryDirectory("correction-bootstrap-malformed"),
            preferences: malformedSuite
        )
        let malformedCorrection = malformedModel.makeTranscriptCorrectionSettings()
        XCTAssertEqual(malformedCorrection.destination, .unavailable)
        XCTAssertFalse(malformedCorrection.isEnabled)
        await malformedModel.close()

        // 4. Fixture launch touches only its isolated fixture suite, leaving caller suite untouched.
        let untouchedCallerSuite = WiltedMacTestPreferences.ephemeral()
        let fixtureModel = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: wiltedTemporaryDirectory("correction-bootstrap-fixture"),
            preferences: untouchedCallerSuite
        )
        XCTAssertNil(untouchedCallerSuite.object(forKey: "wilted.transcriptCorrection.destinationMigrated"))
        XCTAssertEqual(
            fixtureModel.preferences.object(forKey: "wilted.transcriptCorrection.destinationMigrated") as? Bool,
            true
        )
        await fixtureModel.close()
    }

    func testCloudTranscriptionNamesBothServicesAndLeavesOnThisMacUnchanged() throws {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let labeller = AdLabellerPreferences(preferences: preferences)
        let keyStore = ActiveProviderKeyStore.inMemory(preferences: labeller, initialKeys: [.openAIKey: "k"])
        let providers = WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { _ in .ready },
            makeKeySender: { _, _ in WiltedMacFixtureProviderCheckSender() }
        )
        var cloudOn = false
        var consent = false
        let correction = WiltedMacTranscriptCorrectionSettings(
            preferences: preferences,
            providers: providers,
            localModelProbe: { true },
            initialLocalModelAvailability: .available,
            isCloudTranscription: { cloudOn },
            hasGoogleAIConsent: { consent }
        )

        providers.setProvider(.openAIKey)
        providers.setModel("gpt-4o")
        correction.selectDestination(.provider(.openAIKey))
        correction.confirmCloudDestination()
        correction.setEnabled(true)

        // On this Mac: text is unchanged and never mentions Gemini.
        XCTAssertNil(correction.googleCloudServicesNote)
        let localDisclosure = try XCTUnwrap(correction.cloudDisclosureText)
        XCTAssertTrue(localDisclosure.contains("OpenAI"), localDisclosure)
        XCTAssertFalse(localDisclosure.contains("Gemini"), localDisclosure)

        // Google Cloud on with consent: names Gemini for Google downloads and OpenAI for the rest.
        cloudOn = true
        consent = true
        let cloudDisclosure = try XCTUnwrap(correction.cloudDisclosureText)
        XCTAssertTrue(cloudDisclosure.contains("Gemini"), cloudDisclosure)
        XCTAssertTrue(cloudDisclosure.contains("Google downloads"), cloudDisclosure)
        XCTAssertTrue(cloudDisclosure.contains("OpenAI"), cloudDisclosure)
        XCTAssertTrue(cloudDisclosure.contains("already on this Mac"), cloudDisclosure)
        XCTAssertNil(correction.googleCloudServicesNote, "no duplicate disclosure when enabled")

        // Google Cloud on while switch is off: note names both services.
        correction.setEnabled(false)
        XCTAssertNil(correction.cloudDisclosureText)
        let offNote = try XCTUnwrap(correction.googleCloudServicesNote)
        XCTAssertTrue(offNote.contains("Gemini"), offNote)
        XCTAssertTrue(offNote.contains("OpenAI"), offNote)

        // Google Cloud on with This Mac destination: explains it stays local when saving.
        correction.selectDestination(.local)
        let localNote = try XCTUnwrap(correction.googleCloudServicesNote)
        XCTAssertTrue(localNote.contains(WiltedMacTranscriptCorrectionSettings.localDisplayName), localNote)
        XCTAssertTrue(localNote.contains("not on Google's Gemini"), localNote)
    }
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}
