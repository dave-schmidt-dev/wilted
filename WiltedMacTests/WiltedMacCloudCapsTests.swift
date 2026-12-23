import Foundation
import XCTest
@testable import WiltedMac

/// The Google Cloud spending-limit control in Settings: the model method it
/// calls and the values admission reads back. Temporary state directory and a
/// suite-scoped defaults domain only.
@MainActor
final class WiltedMacCloudCapsTests: XCTestCase {
    private func makeModel(_ preferences: UserDefaults) -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("cloud-caps"), preferences: preferences)
        addTeardownBlock { await model.close() }
        return model
    }

    func testDefaultsAreUnchangedUntilTheOwnerSetsALimit() {
        let model = makeModel(WiltedMacTestPreferences.ephemeral())
        XCTAssertEqual(model.automationSettings.cloudSpendCaps, .defaults)
        XCTAssertEqual(WiltedCloudSpendCaps.defaults, WiltedCloudSpendCaps(perThirtyDaysUSD: 5.00))
    }

    func testTheControlWritesNewValuesThatAdmissionAndARelaunchReadBack() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let model = makeModel(preferences)

        model.setCloudCaps(rollingUSD: 8)
        XCTAssertEqual(model.automationSettings.cloudSpendCaps, WiltedCloudSpendCaps(perThirtyDaysUSD: 8))
        model.setCloudCaps(rollingUSD: 12)

        let stored = WiltedMacModel.loadAutomationSettings(from: preferences).cloudSpendCaps
        XCTAssertEqual(stored, WiltedCloudSpendCaps(perThirtyDaysUSD: 12),
                       "admission reads the saved settings, so a change applies to the next job")
        let relaunched = makeModel(preferences)
        XCTAssertEqual(relaunched.automationSettings.cloudSpendCaps, stored, "the limit survives a relaunch")
    }

    func testABadValueKeepsTheCurrentLimitAndTheOtherSettingsAreUntouched() {
        let model = makeModel(WiltedMacTestPreferences.ephemeral())
        let before = model.automationSettings
        model.setCloudCaps(rollingUSD: 2)
        model.setCloudCaps(rollingUSD: .infinity)
        model.setCloudCaps(rollingUSD: -1)

        XCTAssertEqual(model.automationSettings.cloudSpendCaps, WiltedCloudSpendCaps(perThirtyDaysUSD: 2))
        XCTAssertEqual(model.automationSettings.transcriptionModel, before.transcriptionModel)
        XCTAssertEqual(model.automationSettings.processingPolicy, before.processingPolicy)
    }

    func testTheStepperStepsStayInsideWhatSettingsAccept() {
        XCTAssertEqual(WiltedMacModel.cloudRollingCapStep, 1.00)
        let model = makeModel(WiltedMacTestPreferences.ephemeral())
        for limit in [WiltedMacModel.cloudCapRange.lowerBound, WiltedMacModel.cloudCapRange.upperBound] {
            model.setCloudCaps(rollingUSD: limit)
            XCTAssertEqual(model.automationSettings.cloudSpendCaps, WiltedCloudSpendCaps(perThirtyDaysUSD: limit))
        }
        model.setCloudCaps(rollingUSD: 5 + WiltedMacModel.cloudRollingCapStep)
        XCTAssertEqual(model.automationSettings.cloudSpendCaps, WiltedCloudSpendCaps(perThirtyDaysUSD: 6))
    }
}
