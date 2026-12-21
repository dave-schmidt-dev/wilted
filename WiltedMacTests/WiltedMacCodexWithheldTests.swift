import Foundation
import XCTest
import WiltedProducer
@testable import WiltedMac

/// Codex is withheld from labelling and transcript correction because its tools
/// cannot be proven off. A saved Ready is cleared and correction rejects Codex.
@MainActor
final class WiltedMacCodexWithheldTests: XCTestCase {
    private let sentence = "Codex can't be limited to text only, so Wilted won't send transcripts to it."

    /// Counts calls so a test can prove the injected check never ran for Codex.
    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        func bump() { lock.lock(); value += 1; lock.unlock() }
    }

    private func makeSettings(
        preferences: UserDefaults,
        counter: CallCounter = CallCounter()
    ) -> WiltedMacProviderSettings {
        let labeller = AdLabellerPreferences(preferences: preferences)
        let keyStore = ActiveProviderKeyStore.inMemory(preferences: labeller, initialKeys: [:])
        return WiltedMacProviderSettings(
            preferences: preferences,
            keyStore: keyStore,
            check: { _ in counter.bump(); return .ready },
            makeKeySender: { _, _ in WiltedMacFixtureProviderCheckSender() }
        )
    }

    func testSavedReadyForCodexIsClearedAfterRelaunch() throws {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let readinessKey = "wilted.providerReadiness.v1." + AdLabellerProvider.codexCLI.rawValue
        let saved = #"{"configurationFingerprint":"stale","code":"commandLineReady","checkedAt":0}"#
        preferences.set(Data(saved.utf8), forKey: readinessKey)
        AdLabellerPreferences(preferences: preferences).provider = .codexCLI

        let settings = makeSettings(preferences: preferences)

        XCTAssertNil(preferences.data(forKey: readinessKey), "the stale saved Ready must be removed")
        let row = try XCTUnwrap(settings.rows.first { $0.provider == .codexCLI })
        XCTAssertEqual(row.status, "Not ready")
        XCTAssertEqual(row.lastCheckResult, sentence)
        XCTAssertTrue(settings.readinessLine.contains("Not ready"))
    }

    func testCheckingCodexNeverRunsTheCheckAndReturnsFalse() async throws {
        let counter = CallCounter()
        let settings = makeSettings(preferences: WiltedMacTestPreferences.ephemeral(), counter: counter)

        let ready = await settings.check(.codexCLI)

        XCTAssertFalse(ready)
        XCTAssertEqual(counter.count, 0)
        let row = try XCTUnwrap(settings.rows.first { $0.provider == .codexCLI })
        XCTAssertEqual(row.lastCheckResult, sentence)
    }

    func testTranscriptCorrectionRejectsCodex() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let settings = makeSettings(preferences: preferences)
        let correction = WiltedMacTranscriptCorrectionSettings(
            preferences: preferences,
            providers: settings,
            localModelProbe: { true },
            initialLocalModelAvailability: .available
        )

        correction.selectDestinationChoice(.provider(.codexCLI))

        XCTAssertFalse(correction.isConfirmingCloudDestination)
        XCTAssertNil(correction.pendingCloudProvider)
        XCTAssertEqual(correction.destination, .unavailable)
        XCTAssertEqual(correction.switchMessage, sentence)
        XCTAssertFalse(correction.isEnabled)
    }
}
