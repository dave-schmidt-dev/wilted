import Foundation
import XCTest
import WiltedProducer
@testable import WiltedMac

/// Parks a mock at the point where a real check would still be running, until the test lets it go.
/// It replaces a timed delay: the test waits for the check to arrive, acts, then releases it.
/// Both waits yield in a loop and give up after ten seconds, so a broken test fails instead of hanging.
final class ProviderSettingsGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var arrived = false
    private var released = false

    func arm() { lock.withLock { armed = true } }

    /// Called by the mock. Does nothing unless armed; once armed it parks until `release()`.
    func pass() async {
        guard lock.withLock({ if armed { arrived = true }; return armed }) else { return }
        await wait { released }
    }

    /// Suspends until the mock has reached `pass()`.
    func waitForArrival() async { await wait { arrived } }

    func release() { lock.withLock { released = true } }

    private func wait(until flag: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !lock.withLock(flag), Date() < deadline { await Task.yield() }
    }
}

final class ProviderSettingsMockCheckBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _invocations: [AdLabellerProvider] = []
    private var _statusToReturn: [AdLabellerProvider: LabellerCommandLineStatus] = [:]
    let gate = ProviderSettingsGate()

    func setStatus(_ status: LabellerCommandLineStatus, for provider: AdLabellerProvider) {
        lock.withLock { _statusToReturn[provider] = status }
    }

    var invocations: [AdLabellerProvider] {
        lock.withLock { _invocations }
    }

    var invocationCount: Int {
        lock.withLock { _invocations.count }
    }

    func check(provider: AdLabellerProvider) async -> LabellerCommandLineStatus {
        lock.withLock { _invocations.append(provider) }
        await gate.pass()
        return lock.withLock { _statusToReturn[provider] ?? .ready }
    }
}

final class MockKeyCheckSender: LabellerSending, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [LabellerRequest] = []
    private var _failure: LabellerFailure?
    let gate = ProviderSettingsGate()

    var requests: [LabellerRequest] { lock.withLock { _requests } }

    func setFailure(_ failure: LabellerFailure?) {
        lock.withLock { _failure = failure }
    }

    func send(
        _ request: LabellerRequest,
        onRequestStarted: @escaping @Sendable () -> Void,
        onProgress: @escaping @Sendable (LabellerProgress) -> Void
    ) async throws -> LabellerResponse {
        let failure = lock.withLock {
            _requests.append(request)
            return _failure
        }
        onRequestStarted()
        await gate.pass()
        if let failure { throw failure }
        return LabellerResponse(text: "OK", usage: LabellerUsage())
    }
}

final class MockKeySenderFactory: @unchecked Sendable {
    static let providers: [AdLabellerProvider] = [
        .opencodeGoKey, .openRouterKey, .openAIKey, .anthropicKey,
    ]

    private let lock = NSLock()
    private let senders = Dictionary(uniqueKeysWithValues: providers.map { ($0, MockKeyCheckSender()) })
    private var _invocations: [AdLabellerProvider] = []
    private var _slotKeys: [AdLabellerProvider: String] = [:]

    var invocations: [AdLabellerProvider] { lock.withLock { _invocations } }
    var slotKeys: [AdLabellerProvider: String] { lock.withLock { _slotKeys } }

    func sender(for provider: AdLabellerProvider, keySlot: any LabellerKeyStoring) -> any LabellerSending {
        let key = try? keySlot.read()
        lock.withLock {
            _invocations.append(provider)
            if let key { _slotKeys[provider] = key }
        }
        return senders[provider]!
    }

    func checkSender(for provider: AdLabellerProvider) -> MockKeyCheckSender {
        senders[provider]!
    }
}

@MainActor
final class WiltedMacProviderSettingsTests: XCTestCase {
    var mockKeySenders = MockKeySenderFactory()

    func makeSettings(
        initialKeys: [AdLabellerProvider: String] = [:]
    ) -> (settings: WiltedMacProviderSettings, preferences: UserDefaults, keyStore: ActiveProviderKeyStore, mockCheck: ProviderSettingsMockCheckBox) {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let labellerPrefs = AdLabellerPreferences(preferences: preferences)
        let keyStore = ActiveProviderKeyStore.inMemory(preferences: labellerPrefs, initialKeys: initialKeys)
        let mockCheck = ProviderSettingsMockCheckBox()
        let mockKeySenders = MockKeySenderFactory()
        self.mockKeySenders = mockKeySenders
        let settings = WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { await mockCheck.check(provider: $0) },
            makeKeySender: { mockKeySenders.sender(for: $0, keySlot: $1) }
        )
        return (settings, preferences, keyStore, mockCheck)
    }

    // MARK: - Fresh State

    func testFreshStateEqualsTodayChoice() {
        let (settings, _, _, _) = makeSettings()

        XCTAssertEqual(settings.provider, .opencodeGoKey)
        XCTAssertEqual(settings.model, "deepseek-v4.1-flash")
        XCTAssertEqual(settings.level, "low")
        XCTAssertFalse(settings.usesTypedModel)
        XCTAssertEqual(settings.modelChoices.map(\.id), ["deepseek-v4.1-flash", "deepseek-v4-pro"])
        XCTAssertEqual(settings.levelChoices, ["default", "low", "high", "max"])
        XCTAssertEqual(settings.levelLabel(settings.level), "Low")

        let expectedOrder: [AdLabellerProvider] = [
            .openCodeCLI, .claudeCodeCLI, .codexCLI,
            .opencodeGoKey, .openRouterKey, .openAIKey, .anthropicKey,
        ]
        XCTAssertEqual(settings.rows.map(\.id), expectedOrder)
        XCTAssertEqual(settings.rows.first(where: { $0.id == .opencodeGoKey })?.isChosen, true)
        for row in settings.rows where row.id != .opencodeGoKey {
            XCTAssertFalse(row.isChosen, "\(row.id) should not be chosen")
        }
    }

    /// A checked provider persists only a readiness code, a fresh settings object restores it without
    /// another provider call, and changing its configuration clears it. The command-line row changes the
    /// model; the saved-key row replaces the key, and its key text is never persisted.
    func testReadinessPersistsAsACodeAndClearsWhenItsConfigurationChanges() async throws {
        struct Case {
            let label: String
            let provider: AdLabellerProvider
            let setUp: @MainActor (WiltedMacProviderSettings) -> Void
            let code: String
            let secret: String?
            let change: @MainActor (WiltedMacProviderSettings) -> Void
            let expectedProviderCalls: Int
        }
        let fakeKey = "test-only-fake-provider-key"
        let cases = [
            Case(label: "command-line tool", provider: .openCodeCLI,
                 setUp: { $0.setProvider(.openCodeCLI) }, code: "commandLineReady", secret: nil,
                 change: { $0.setModel("deepseek-v4-pro") }, expectedProviderCalls: 1),
            Case(label: "saved key", provider: .openAIKey,
                 setUp: { settings in
                     settings.setProvider(.openAIKey)
                     settings.setModel("gpt-4o")
                     settings.saveKey(fakeKey, for: .openAIKey)
                 }, code: "keyReady", secret: fakeKey,
                 change: { $0.saveKey("another-test-only-fake-key", for: .openAIKey) }, expectedProviderCalls: 0),
        ]
        for test in cases {
            let (settings, preferences, keyStore, mockCheck) = makeSettings()
            test.setUp(settings)
            await settings.check(test.provider)
            XCTAssertEqual(settings.rows.first(where: { $0.id == test.provider })?.status, "Ready", test.label)

            let saved = try XCTUnwrap(preferences.data(forKey: "wilted.providerReadiness.v1.\(test.provider.rawValue)"), test.label)
            let savedText = try XCTUnwrap(String(data: saved, encoding: .utf8), test.label)
            XCTAssertTrue(savedText.contains(test.code), test.label)
            if let secret = test.secret { XCTAssertFalse(savedText.contains(secret), test.label) }

            let reopened = WiltedMacProviderSettings(
                preferences: preferences,
                keyStore: keyStore,
                check: { await mockCheck.check(provider: $0) }
            )
            XCTAssertEqual(reopened.rows.first(where: { $0.id == test.provider })?.status, "Ready", test.label)
            XCTAssertEqual(mockCheck.invocationCount, test.expectedProviderCalls,
                           "\(test.label): restoring readiness must not call the provider again.")

            test.change(reopened)
            XCTAssertEqual(reopened.rows.first(where: { $0.id == test.provider })?.status, "Not checked", test.label)
            XCTAssertNil(preferences.data(forKey: "wilted.providerReadiness.v1.\(test.provider.rawValue)"), test.label)
        }
    }

    func testNewerEpisodeEvidenceUpdatesReadinessLineWithoutAProviderCheck() async {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let labeller = AdLabellerPreferences(preferences: preferences)
        labeller.isEnabled = true
        let keyStore = ActiveProviderKeyStore.inMemory(preferences: labeller)
        let occurredAt = Date().addingTimeInterval(60)
        let evidence = WiltedMacProviderEpisodeEvidence(
            modelID: "deepseek-v4.1-flash",
            level: "low",
            keyGeneration: nil,
            occurredAt: occurredAt,
            succeeded: true
        )
        let mockCheck = ProviderSettingsMockCheckBox()
        let settings = WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { await mockCheck.check(provider: $0) },
            latestEpisodeEvidence: { $0 == .openCodeCLI ? evidence : nil }
        )
        settings.setProvider(.openCodeCLI)

        XCTAssertEqual(settings.readinessLine, "Ready: OpenCode · Last episode succeeded.")
        XCTAssertEqual(mockCheck.invocationCount, 0)

        let olderEvidence = WiltedMacProviderEpisodeEvidence(
            modelID: "deepseek-v4.1-flash",
            level: "low",
            keyGeneration: nil,
            occurredAt: .distantPast,
            succeeded: true
        )
        let olderEvidenceSettings = WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { await mockCheck.check(provider: $0) },
            latestEpisodeEvidence: { $0 == .openCodeCLI ? olderEvidence : nil }
        )
        mockCheck.setStatus(.notFound, for: .openCodeCLI)
        await olderEvidenceSettings.check(.openCodeCLI)
        XCTAssertEqual(olderEvidenceSettings.readinessLine, "Not ready: OpenCode · Last provider check: Tool not found on this Mac.")

        olderEvidenceSettings.setModel("deepseek-v4-pro")
        olderEvidenceSettings.setModel("deepseek-v4.1-flash")
        let reopened = WiltedMacProviderSettings(preferences: preferences, keyStore: keyStore,
            latestEpisodeEvidence: { _ in olderEvidence })
        XCTAssertEqual(reopened.rows.first { $0.id == .openCodeCLI }?.status, "Not checked")

        labeller.isEnabled = false
        XCTAssertEqual(settings.readinessLine, "Not checked: OpenCode · Check it in Providers.")
    }

    func testKeyProviderEpisodeEvidenceMustMatchSavedKeyGeneration() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let labeller = AdLabellerPreferences(preferences: preferences)
        labeller.isEnabled = true
        labeller.setModelID("gpt-4o", for: .openAIKey)
        let keyStore = ActiveProviderKeyStore.inMemory(
            preferences: labeller,
            initialKeys: [.openAIKey: "test-only-fake-key"]
        )
        var evidence = WiltedMacProviderEpisodeEvidence(
            modelID: "gpt-4o",
            level: "low",
            keyGeneration: 0,
            occurredAt: Date().addingTimeInterval(60),
            succeeded: true
        )
        let settings = WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { _ in .notFound },
            latestEpisodeEvidence: { $0 == .openAIKey ? evidence : nil }
        )
        settings.setProvider(.openAIKey)
        XCTAssertEqual(settings.readinessLine, "Ready: OpenAI · Last episode succeeded.")

        settings.saveKey("test-only-replacement-key", for: .openAIKey)
        XCTAssertEqual(settings.readinessLine, "Not checked: OpenAI · Check it in Providers.")

        evidence = WiltedMacProviderEpisodeEvidence(
            modelID: "gpt-4o",
            level: "low",
            keyGeneration: 1,
            occurredAt: Date().addingTimeInterval(120),
            succeeded: true
        )
        XCTAssertEqual(settings.readinessLine, "Ready: OpenAI · Last episode succeeded.")
    }

    // MARK: - Provider Switching

    func testProviderSwitchKeepsEachProviderOwnModelAndLevel() {
        let (settings, _, _, _) = makeSettings()

        // 1. OpenCode Go Key: customize model & level
        settings.setModel("deepseek-v4-pro")
        settings.setLevel("high")
        XCTAssertEqual(settings.model, "deepseek-v4-pro")
        XCTAssertEqual(settings.level, "high")

        // 2. Switch to Claude Code CLI
        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(settings.provider, .claudeCodeCLI)
        XCTAssertEqual(settings.model, "claude-sonnet-5-5")
        XCTAssertEqual(settings.level, "low")
        settings.setModel("claude-opus-5-5")
        settings.setLevel("max")
        XCTAssertEqual(settings.model, "claude-opus-5-5")
        XCTAssertEqual(settings.level, "max")

        // 3. Switch to Codex CLI
        settings.setProvider(.codexCLI)
        XCTAssertEqual(settings.provider, .codexCLI)
        XCTAssertEqual(settings.model, "gpt-6.1-terra")
        XCTAssertEqual(settings.level, "low")
        settings.setLevel("xhigh")
        XCTAssertEqual(settings.level, "xhigh")

        // 4. Switch back to OpenCode Go Key
        settings.setProvider(.opencodeGoKey)
        XCTAssertEqual(settings.model, "deepseek-v4-pro")
        XCTAssertEqual(settings.level, "high")

        // 5. Switch back to Claude Code CLI
        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(settings.model, "claude-opus-5-5")
        XCTAssertEqual(settings.level, "max")

        // 6. Switch back to Codex CLI
        settings.setProvider(.codexCLI)
        XCTAssertEqual(settings.model, "gpt-6.1-terra")
        XCTAssertEqual(settings.level, "xhigh")
    }

    // MARK: - Unsupported Level Refused

    func testUnsupportedLevelRefused() {
        let (settings, _, _, _) = makeSettings()
        settings.setProvider(.openCodeCLI)
        XCTAssertEqual(settings.model, "deepseek-v4.1-flash")
        XCTAssertEqual(settings.level, "low")
        XCTAssertNil(settings.levelMessage)

        // "medium" is not in deepseek-v4.1-flash's supported levels: ["default", "low", "high", "max"]
        settings.setLevel("medium")
        XCTAssertEqual(settings.level, "low", "Level must remain unchanged when unsupported")
        XCTAssertNotNil(settings.levelMessage)

        // Valid level clears the message and updates
        settings.setLevel("high")
        XCTAssertEqual(settings.level, "high")
        XCTAssertNil(settings.levelMessage)
    }

    // MARK: - Level Moves When Model Changes

    func testLevelMovesWhenModelChanges() {
        let (settings, _, _, _) = makeSettings()
        settings.setProvider(.claudeCodeCLI)
        XCTAssertEqual(settings.model, "claude-sonnet-5-5")

        // Claude Sonnet supports ["low", "medium", "high", "xhigh", "max"]
        settings.setLevel("xhigh")
        XCTAssertEqual(settings.level, "xhigh")

        // Claude Haiku supports ["low", "medium", "high"] (no xhigh or max)
        settings.setModel("claude-haiku-5-5")
        XCTAssertEqual(settings.model, "claude-haiku-5-5")
        XCTAssertEqual(settings.level, "low", "Should move to 'low' because xhigh is unsupported by Haiku")

        // When new model supports current level, it stays
        settings.setLevel("medium")
        settings.setModel("claude-sonnet-5-5")
        XCTAssertEqual(settings.level, "medium", "Medium is supported by Sonnet, so it should stay")
    }

    // MARK: - Typed Model for OpenAI and OpenRouter

    func testTypedModelForOpenAIAndOpenRouterBlankRefused() {
        let (settings, _, _, _) = makeSettings()

        // 1. OpenRouter
        settings.setProvider(.openRouterKey)
        XCTAssertTrue(settings.usesTypedModel)
        XCTAssertEqual(settings.modelChoices.count, 0)
        XCTAssertEqual(settings.model, "")

        // Blank typed model refused
        settings.typedModel = "   \n  "
        settings.saveTypedModel()
        XCTAssertEqual(settings.model, "")
        XCTAssertEqual(settings.typedModelMessage, "Enter a model id first.")

        // Valid typed model saved
        settings.typedModel = "  anthropic/claude-3.5-sonnet  "
        settings.saveTypedModel()
        XCTAssertEqual(settings.model, "anthropic/claude-3.5-sonnet")
        XCTAssertEqual(settings.typedModel, "anthropic/claude-3.5-sonnet")
        XCTAssertNil(settings.typedModelMessage)
        XCTAssertEqual(settings.levelChoices, ["low", "medium", "high"])

        // 2. OpenAI
        settings.setProvider(.openAIKey)
        XCTAssertTrue(settings.usesTypedModel)
        XCTAssertEqual(settings.modelChoices.count, 0)
        XCTAssertEqual(settings.model, "")

        // Blank typed model refused
        settings.typedModel = ""
        settings.saveTypedModel()
        XCTAssertEqual(settings.model, "")
        XCTAssertNotNil(settings.typedModelMessage)

        // Valid model saved
        settings.typedModel = "gpt-4o"
        settings.saveTypedModel()
        XCTAssertEqual(settings.model, "gpt-4o")
        XCTAssertNil(settings.typedModelMessage)
    }

    // MARK: - Level Labels

    func testLevelLabelMappings() {
        let (settings, _, _, _) = makeSettings()

        XCTAssertEqual(settings.levelLabel("low"), "Low")
        XCTAssertEqual(settings.levelLabel("medium"), "Medium")
        XCTAssertEqual(settings.levelLabel("high"), "High")
        XCTAssertEqual(settings.levelLabel("xhigh"), "Extra high")
        XCTAssertEqual(settings.levelLabel("extra high"), "Extra high")
        XCTAssertEqual(settings.levelLabel("max"), "Max")
        XCTAssertEqual(settings.levelLabel("default"), "Default")
    }

    // MARK: - Row Status Across States

    func testRowStatusTextAcrossStates() async throws {
        let (settings, _, keyStore, mockCheck) = makeSettings()

        // Key provider initial states
        let openCodeGoRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .opencodeGoKey }))
        XCTAssertEqual(openCodeGoRow.kind, "Key")
        XCTAssertEqual(openCodeGoRow.status, "No key")

        let anthropicRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .anthropicKey }))
        XCTAssertEqual(anthropicRow.kind, "Key")
        XCTAssertEqual(anthropicRow.status, "No key")

        try? keyStore.slot(for: .anthropicKey).save("sk-ant-test")
        let anthropicReadyRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .anthropicKey }))
        XCTAssertEqual(anthropicReadyRow.status, "Not checked")
        XCTAssertNil(anthropicReadyRow.lastCheckResult)

        try? keyStore.slot(for: .opencodeGoKey).save("sk-open-test")
        let openCodeGoReadyRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .opencodeGoKey }))
        XCTAssertEqual(openCodeGoReadyRow.status, "Not checked")

        // Command-line provider initial state
        let cliRowInitial = try XCTUnwrap(settings.rows.first(where: { $0.id == .openCodeCLI }))
        XCTAssertEqual(cliRowInitial.kind, "Command-line tool")
        XCTAssertEqual(cliRowInitial.status, "Not checked")

        // Mock check returning notFound
        mockCheck.setStatus(.notFound, for: .openCodeCLI)
        await settings.check(.openCodeCLI)
        let cliNotFoundRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .openCodeCLI }))
        XCTAssertEqual(cliNotFoundRow.status, "Not ready")
        XCTAssertEqual(cliNotFoundRow.lastCheckResult, "Tool not found on this Mac")

        // Mock check returning notSignedIn
        mockCheck.setStatus(.notSignedIn, for: .claudeCodeCLI)
        await settings.check(.claudeCodeCLI)
        let cliNotSignedInRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .claudeCodeCLI }))
        XCTAssertEqual(cliNotSignedInRow.status, "Not ready")
        XCTAssertEqual(cliNotSignedInRow.lastCheckResult, "Not signed in")

        // Mock check returning ready
        mockCheck.setStatus(.ready, for: .claudeCodeCLI)
        await settings.check(.claudeCodeCLI)
        let cliReadyRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .claudeCodeCLI }))
        XCTAssertEqual(cliReadyRow.status, "Ready")

        // Mock check returning failed sentence
        mockCheck.setStatus(.failed("Custom error description"), for: .openCodeCLI)
        await settings.check(.openCodeCLI)
        let cliFailedRow = try XCTUnwrap(settings.rows.first(where: { $0.id == .openCodeCLI }))
        XCTAssertEqual(cliFailedRow.status, "Not ready")
        XCTAssertEqual(cliFailedRow.lastCheckResult, "Custom error description")
    }

    // MARK: - Key Storage Safety

    func testSaveKeyNeverStoredInPreferencesAndTrimsRefusesBlank() {
        let (settings, preferences, keyStore, _) = makeSettings()

        // 1. Refuses blank
        settings.saveKey("   \t  ", for: .anthropicKey)
        XCTAssertEqual(settings.keyMessage, "Enter a provider key first.")
        XCTAssertFalse(keyStore.slot(for: .anthropicKey).hasKey())

        // 2. Saves trimmed key to keyStore
        let secretKey = "anthropic-secret-token-XYZ-789"
        XCTAssertFalse(settings.hasSavedKey(for: .anthropicKey))
        settings.saveKey("  \(secretKey)  \n", for: .anthropicKey)
        XCTAssertNil(settings.keyMessage)
        XCTAssertTrue(settings.hasSavedKey(for: .anthropicKey))
        XCTAssertFalse(settings.hasSavedKey(for: .opencodeGoKey))
        XCTAssertFalse(TranscriptCorrectionPreferences(preferences: preferences).isEnabled,
                       "saving an ad-finding key must never enable transcript correction")
        XCTAssertTrue(keyStore.slot(for: .anthropicKey).hasKey())
        XCTAssertEqual(try? keyStore.slot(for: .anthropicKey).read(), secretKey)

        // 3. Assert UserDefaults dictionary has no value equal to the key
        for (key, value) in preferences.dictionaryRepresentation() {
            XCTAssertFalse(String(describing: value).contains(secretKey), "Key appeared in preferences key '\(key)'!")
        }

        // 4. Remove key
        settings.removeKey(for: .anthropicKey)
        XCTAssertFalse(settings.hasSavedKey(for: .anthropicKey))
        XCTAssertFalse(keyStore.slot(for: .anthropicKey).hasKey())
    }

    // MARK: - Check Constraints & Concurrency

    func testCheckRunsOnlyForCommandLineProvidersAndIgnoresConcurrentCall() async {
        let (settings, _, _, mockCheck) = makeSettings()

        // 1. Key providers are ignored
        await settings.check(.opencodeGoKey)
        await settings.check(.anthropicKey)
        await settings.check(.openRouterKey)
        await settings.check(.openAIKey)
        XCTAssertEqual(mockCheck.invocationCount, 0, "Check must never run for key providers")

        // 2. Command-line provider concurrency
        mockCheck.gate.arm()
        let task1 = Task {
            await settings.check(.openCodeCLI)
        }

        // Wait until task1's check is running, held open by the gate
        await mockCheck.gate.waitForArrival()
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openCodeCLI })?.status, "Checking...")

        // Attempt second concurrent check for openCodeCLI
        await settings.check(.openCodeCLI)

        mockCheck.gate.release()
        _ = await task1.value

        XCTAssertEqual(mockCheck.invocationCount, 1, "Concurrent check should have been ignored")
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openCodeCLI })?.status, "Ready")
    }

    /// Case "no saved keys": only the three tools are checked and no key provider is. Case "four saved
    /// keys": the tools are checked the same way and every key provider sends one request and is ready.
    func testCheckAllChecksEveryCommandLineToolOnceAndNoKeyProvider() async {
        for (label, withKeys) in [("no saved keys", false), ("four saved keys", true)] {
            let keys: [AdLabellerProvider: String] = withKeys
                ? Dictionary(uniqueKeysWithValues: MockKeySenderFactory.providers.map { ($0, "fake-\($0.rawValue)-key") })
                : [:]
            let (settings, _, _, mockCheck) = makeSettings(initialKeys: keys)
            if withKeys {
                settings.setProvider(.openRouterKey)
                settings.setModel("anthropic/claude-3.5-sonnet")
                settings.setProvider(.openAIKey)
                settings.setModel("gpt-4o")
            } else {
                mockCheck.setStatus(.notSignedIn, for: .claudeCodeCLI)
            }

            await settings.checkAll()

            // Codex is withheld: Check all never asks it, and its row shows the refusal.
            XCTAssertEqual(Set(mockCheck.invocations), [.openCodeCLI, .claudeCodeCLI], label)
            XCTAssertEqual(mockCheck.invocationCount, 2, label)
            XCTAssertEqual(settings.rows.first(where: { $0.id == .codexCLI })?.status, "Not ready", label)
            XCTAssertFalse(settings.isCheckingAny, label)
            XCTAssertEqual(settings.rows.first(where: { $0.id == .openCodeCLI })?.status, "Ready", label)
            if withKeys {
                XCTAssertEqual(Set(mockKeySenders.invocations), Set(MockKeySenderFactory.providers), label)
                XCTAssertEqual(mockKeySenders.slotKeys, keys, label)
                for provider in MockKeySenderFactory.providers {
                    XCTAssertEqual(mockKeySenders.checkSender(for: provider).requests.count, 1, "\(label) \(provider)")
                    XCTAssertEqual(settings.rows.first(where: { $0.id == provider })?.status, "Ready", "\(label) \(provider)")
                    XCTAssertEqual(settings.rows.first(where: { $0.id == provider })?.lastCheckResult, "Passed", "\(label) \(provider)")
                }
            } else {
                XCTAssertEqual(settings.rows.first(where: { $0.id == .claudeCodeCLI })?.status, "Not ready", label)
            }
        }
    }

    func testKeyCheckWithoutSavedKeyShowsNoKeySetAndSendsNothing() async {
        let (settings, _, _, mockCheck) = makeSettings()

        for provider in MockKeySenderFactory.providers {
            await settings.check(provider)
            let expectedStatus = (provider == .openRouterKey || provider == .openAIKey) ? "Not ready" : "No key"
            XCTAssertEqual(settings.rows.first(where: { $0.id == provider })?.status, expectedStatus)
        }

        XCTAssertTrue(mockKeySenders.invocations.isEmpty)
        XCTAssertEqual(mockCheck.invocationCount, 0)
    }

    /// Two failure sets over the same four saved keys. Every case also holds the tiny request (prompt and
    /// purpose), the key reaching its slot, and no key text in any status.
    func testKeyChecksUseTinyRequestAndMapOutcomesWithoutShowingKeys() async throws {
        struct Case {
            let label: String
            let openRouterModel: String
            let failures: [AdLabellerProvider: LabellerFailure]
            let expected: [AdLabellerProvider: (status: String, result: String?)]
            let keyFor: (AdLabellerProvider) -> String
        }
        let cases = [
            Case(label: "rejected and temporary", openRouterModel: "anthropic/claude-3.5-sonnet",
                 failures: [.openAIKey: .keyRejected, .anthropicKey: .temporary],
                 expected: [.opencodeGoKey: ("Ready", "Passed"), .openRouterKey: ("Ready", nil),
                            .openAIKey: ("Not ready", "Key rejected"), .anthropicKey: ("Not ready", "Service unavailable")],
                 keyFor: { [.opencodeGoKey: "fake-opencode-key", .openRouterKey: "fake-openrouter-key",
                            .openAIKey: "fake-openai-key", .anthropicKey: "fake-anthropic-key"][$0]! }),
            Case(label: "four other failure kinds", openRouterModel: "example/model",
                 failures: [.opencodeGoKey: .rateLimited(retryAfter: 30), .openRouterKey: .usageLimit,
                            .openAIKey: .modelUnavailable, .anthropicKey: .unusableAnswer],
                 expected: [.opencodeGoKey: ("Not ready", "Too many requests"), .openRouterKey: ("Not ready", "Provider usage limit"),
                            .openAIKey: ("Not ready", "Model unavailable"), .anthropicKey: ("Not ready", "No usable response")],
                 keyFor: { "key-\($0.rawValue)" }),
        ]
        for test in cases {
            let fakeKeys = Dictionary(uniqueKeysWithValues: MockKeySenderFactory.providers.map { ($0, test.keyFor($0)) })
            let (settings, _, _, _) = makeSettings(initialKeys: fakeKeys)
            settings.setProvider(.openRouterKey)
            settings.setModel(test.openRouterModel)
            settings.setProvider(.openAIKey)
            settings.setModel("gpt-4o")
            for (provider, failure) in test.failures {
                mockKeySenders.checkSender(for: provider).setFailure(failure)
            }

            for provider in MockKeySenderFactory.providers {
                await settings.check(provider)
            }

            for provider in MockKeySenderFactory.providers {
                let label = "\(test.label): \(provider)"
                let row = try XCTUnwrap(settings.rows.first(where: { $0.provider == provider }), label)
                let expected = try XCTUnwrap(test.expected[provider], label)
                XCTAssertEqual(row.status, expected.status, label)
                if let result = expected.result { XCTAssertEqual(row.lastCheckResult, result, label) }
            }
            XCTAssertEqual(mockKeySenders.invocations, MockKeySenderFactory.providers, test.label)
            XCTAssertEqual(mockKeySenders.slotKeys, fakeKeys, test.label)

            for provider in MockKeySenderFactory.providers {
                let label = "\(test.label): \(provider)"
                let requests = mockKeySenders.checkSender(for: provider).requests
                XCTAssertEqual(requests.count, 1, label)
                XCTAssertEqual(requests.first?.prompt, "Reply OK.", label)
                XCTAssertEqual(requests.first?.purpose, .providerCheck, label)
                XCTAssertFalse(settings.rows.first(where: { $0.id == provider })!.status.contains(fakeKeys[provider]!), label)
            }
        }
    }

    func testCheckDoesNotSendWhenSavedProviderModelIsInvalid() async {
        let (settings, _, _, _) = makeSettings(initialKeys: [.openAIKey: "fake-openai-key"])
        settings.setProvider(.openAIKey)
        settings.setModel("")

        let succeeded = await settings.check(.openAIKey)

        XCTAssertFalse(succeeded)
        XCTAssertTrue(mockKeySenders.invocations.isEmpty)
        let row = settings.rows.first(where: { $0.id == .openAIKey })
        XCTAssertEqual(row?.status, "Not ready")
        XCTAssertNil(row?.lastCheckResult)
    }

    func testConcurrentKeyChecksSendOnlyOneRequest() async {
        let (settings, _, _, _) = makeSettings(initialKeys: [.openAIKey: "fake-openai-key"])
        settings.setProvider(.openAIKey)
        settings.setModel("gpt-4o")
        let gate = mockKeySenders.checkSender(for: .openAIKey).gate
        gate.arm()

        let first = Task { await settings.check(.openAIKey) }
        await gate.waitForArrival()
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openAIKey })?.status, "Checking...")
        await settings.check(.openAIKey)
        gate.release()
        await first.value

        XCTAssertEqual(mockKeySenders.invocations, [.openAIKey])
        XCTAssertEqual(mockKeySenders.checkSender(for: .openAIKey).requests.count, 1)
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openAIKey })?.status, "Ready")
    }

    func testChangingModelWhileKeyCheckRunsDropsTheOldResult() async {
        let (settings, _, _, _) = makeSettings(initialKeys: [.openRouterKey: "fake-openrouter-key"])
        settings.setProvider(.openRouterKey)
        settings.setModel("vendor/first-model")
        let gate = mockKeySenders.checkSender(for: .openRouterKey).gate
        gate.arm()

        let checking = Task { await settings.check(.openRouterKey) }
        await gate.waitForArrival()
        settings.setModel("vendor/second-model")
        gate.release()
        let succeeded = await checking.value

        let row = settings.rows.first(where: { $0.id == .openRouterKey })
        XCTAssertFalse(succeeded, "a stale check cannot clear a provider pause")
        XCTAssertEqual(row?.status, "Not checked")
        XCTAssertNil(row?.lastCheckResult)
    }

    func testSavingOrRemovingKeyClearsCachedCheckAndOldInFlightResult() async {
        let (settings, _, keyStore, _) = makeSettings(initialKeys: [.openAIKey: "fake-old-openai-key"])
        settings.setProvider(.openAIKey)
        settings.setModel("gpt-4o")
        mockKeySenders.checkSender(for: .openAIKey).setFailure(.keyRejected)
        await settings.check(.openAIKey)
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openAIKey })?.status, "Not ready")
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openAIKey })?.lastCheckResult, "Key rejected")

        let gate = mockKeySenders.checkSender(for: .openAIKey).gate
        gate.arm()
        let staleCheck = Task { await settings.check(.openAIKey) }
        await gate.waitForArrival()
        settings.saveKey("fake-new-openai-key", for: .openAIKey)
        gate.release()
        await staleCheck.value
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openAIKey })?.status, "Not checked")
        XCTAssertNil(settings.rows.first(where: { $0.id == .openAIKey })?.lastCheckResult)

        settings.removeKey(for: .openAIKey)
        XCTAssertFalse(keyStore.savedKeyPresent(for: .openAIKey))
        XCTAssertEqual(settings.rows.first(where: { $0.id == .openAIKey })?.status, "No key")
    }

    // MARK: - ReadinessLine Priority

    func testReadinessLinePriority() async {
        let (settings, _, keyStore, mockCheck) = makeSettings()

        // Priority 1: No model chosen
        settings.setProvider(.openRouterKey)
        XCTAssertEqual(settings.readinessLine, "Not ready: OpenRouter · Choose a valid model and thinking level.")

        // Priority 2: Key provider with no key
        settings.setModel("anthropic/claude-3.5-sonnet")
        XCTAssertEqual(settings.readinessLine, "No key: OpenRouter.")

        try? keyStore.slot(for: .openRouterKey).save("sk-openrouter-key")
        XCTAssertEqual(settings.readinessLine, "Not checked: OpenRouter · Check it in Providers.")

        // Priority 3: Command-line provider not found or not signed in per last check (if checked)
        settings.setProvider(.claudeCodeCLI)

        // Before check: not checked
        XCTAssertEqual(settings.readinessLine, "Not checked: Claude Code · Check it in Providers.")

        // When checked and not found
        mockCheck.setStatus(.notFound, for: .claudeCodeCLI)
        await settings.check(.claudeCodeCLI)
        XCTAssertEqual(settings.readinessLine, "Not ready: Claude Code · Last provider check: Tool not found on this Mac.")

        // When checked and not signed in
        mockCheck.setStatus(.notSignedIn, for: .claudeCodeCLI)
        await settings.check(.claudeCodeCLI)
        XCTAssertEqual(settings.readinessLine, "Not ready: Claude Code · Last provider check: Not signed in.")

        // When checked and failed
        mockCheck.setStatus(.failed("Service timeout"), for: .claudeCodeCLI)
        await settings.check(.claudeCodeCLI)
        XCTAssertEqual(settings.readinessLine, "Not ready: Claude Code · Last provider check: Service timeout.")

        // When checked and ready -> Priority 4
        mockCheck.setStatus(.ready, for: .claudeCodeCLI)
        await settings.check(.claudeCodeCLI)
        XCTAssertEqual(settings.readinessLine, "Ready: Claude Code · Last provider check passed.")
    }
}
