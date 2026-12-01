import Foundation
import XCTest
import WiltedProducer
@testable import WiltedMac

/// The warning shown under the chosen ad finding service when it can't be used.
extension WiltedMacProviderSettingsTests {
    func testSelectedProviderWarningAcrossStates() async {
        let (settings, preferences, _, mockCheck) = makeSettings()
        let labeller = AdLabellerPreferences(preferences: preferences)

        // Nothing is flagged while ad finding is off.
        settings.setProvider(.opencodeGoKey)
        labeller.isEnabled = false
        XCTAssertNil(settings.selectedProviderWarning)
        labeller.isEnabled = true

        // A never-checked provider is not a failure.
        settings.setProvider(.openCodeCLI)
        XCTAssertNil(settings.selectedProviderWarning)

        // Failed CLI provider check
        mockCheck.setStatus(.notFound, for: .openCodeCLI)
        await settings.check(.openCodeCLI)
        XCTAssertEqual(settings.selectedProviderWarning, "Ad finding can't use this provider: Tool not found on this Mac.")

        // Ready CLI provider clears warning
        mockCheck.setStatus(.ready, for: .openCodeCLI)
        await settings.check(.openCodeCLI)
        XCTAssertNil(settings.selectedProviderWarning)

        // Keyless key provider with valid model
        settings.setProvider(.opencodeGoKey)
        XCTAssertEqual(settings.selectedProviderWarning, "Ad finding can't use this provider: No key.")

        // Invalid model
        settings.setProvider(.openRouterKey)
        XCTAssertEqual(
            settings.selectedProviderWarning,
            "Ad finding can't use this provider: Choose a valid model and thinking level."
        )

        // Saved key, never checked -> Not checked; failed check -> Key rejected; passed -> nil
        settings.setModel("anthropic/claude-3.5-sonnet")
        settings.saveKey("sk-openrouter-test", for: .openRouterKey)
        XCTAssertNil(settings.selectedProviderWarning)

        mockKeySenders.checkSender(for: .openRouterKey).setFailure(.keyRejected)
        await settings.check(.openRouterKey)
        XCTAssertEqual(settings.selectedProviderWarning, "Ad finding can't use this provider: Key rejected.")

        mockKeySenders.checkSender(for: .openRouterKey).setFailure(nil)
        await settings.check(.openRouterKey)
        XCTAssertNil(settings.selectedProviderWarning)
    }
}
