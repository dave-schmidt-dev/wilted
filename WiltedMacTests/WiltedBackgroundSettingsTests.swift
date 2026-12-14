import AppKit
import SwiftUI
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedBackgroundSettingsTests: XCTestCase {
    static let renderEvidencePrefix = "wilted-background-settings"

    func testEffectiveStateNeedsBothSavedConsentAndEnabledSystemRegistration() {
        let preferences = WiltedMacTestPreferences.ephemeral()
        for status in [WiltedBackgroundService.Status.enabled, .requiresApproval, .notRegistered, .notFound] {
            preferences.set(false, forKey: WiltedBackgroundService.consentPreferenceKey)
            XCTAssertFalse(WiltedBackgroundService.isEnabled(preferences: preferences, status: status))
        }
        preferences.set(true, forKey: WiltedBackgroundService.consentPreferenceKey)
        XCTAssertTrue(WiltedBackgroundService.isEnabled(preferences: preferences, status: .enabled))
        for status in [WiltedBackgroundService.Status.requiresApproval, .notRegistered, .notFound, .unknown] {
            XCTAssertFalse(WiltedBackgroundService.isEnabled(preferences: preferences, status: status))
        }
    }

    func testSettingsExplainsHowToReloadAStaleClock() {
        let directory = wiltedTemporaryDirectory("background-settings-stale-clock")
        let preferences = WiltedMacTestPreferences.ephemeral()
        preferences.set(true, forKey: WiltedBackgroundService.consentPreferenceKey)
        let service = WiltedBackgroundServiceFake(status: .enabled)
        service.clockCurrent = false
        let controller = WiltedBackgroundSettingsController(
            preferences: preferences, service: service, history: WiltedBackgroundHistory(directory: directory)
        )

        XCTAssertTrue(controller.statusMessage.contains("current clock is not running"))
        XCTAssertTrue(controller.statusMessage.contains("off and on"))
    }

    func testFirstEnableRegistersOnceWhenMacOSHasNoRecord() throws {
        for initial in [WiltedBackgroundService.Status.notFound, .notRegistered] {
            var calls = 0
            let result = try WiltedBackgroundService.requestRegistration(from: initial) {
                calls += 1
                return .enabled
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(result, .enabled)
        }
    }

    func testFirstEnablePreservesApprovalAndRegistrationFailures() throws {
        let pending = try WiltedBackgroundService.requestRegistration(from: .notFound) { .requiresApproval }
        XCTAssertEqual(pending, .requiresApproval)
        XCTAssertFalse(pending.isApproved)
        let missing = try WiltedBackgroundService.requestRegistration(from: .notFound) { .notFound }
        XCTAssertFalse(missing.isApproved)
        XCTAssertThrowsError(try WiltedBackgroundService.requestRegistration(from: .notFound) {
            throw WiltedBackgroundServiceFakeFailure.rawDiagnostic
        })
    }

    func testExplicitEnableDoesNotRegisterAgainOrGuessAnUnknownStatus() throws {
        for status in [WiltedBackgroundService.Status.enabled, .requiresApproval] {
            let result = try WiltedBackgroundService.requestRegistration(from: status) {
                XCTFail("Do not register an existing Login Item again")
                return .enabled
            }
            XCTAssertEqual(result, status)
        }
        for status in [WiltedBackgroundService.Status.unknown, .unsupported] {
            XCTAssertThrowsError(try WiltedBackgroundService.requestRegistration(from: status) {
                XCTFail("Do not register when the service state is unavailable")
                return .enabled
            })
        }
    }

    func testActivationAndRepeatedStatusChecksNeverRegisterOrChangeConsent() throws {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let service = WiltedBackgroundServiceFake(status: .enabled)
        let history = WiltedBackgroundHistory(directory: wiltedTemporaryDirectory("background-settings-refresh"))
        let controller = WiltedBackgroundSettingsController(preferences: preferences, service: service, history: history)

        for _ in 0..<4 {
            controller.refresh()
            XCTAssertFalse(controller.isEnabled)
        }

        XCTAssertFalse(preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey))
        XCTAssertEqual(service.enableCalls, 0)
        XCTAssertEqual(service.disableCalls, 0)
        XCTAssertEqual(controller.serviceStatus, .enabled)
        XCTAssertTrue(controller.statusMessage.contains("remains registered"))
        XCTAssertTrue(controller.canOpenLoginItems)
    }

    func testRegistrationAloneDoesNotPromiseWorkOnAnUnreadyLibrary() async {
        let service = WiltedBackgroundServiceFake(status: .enabled)
        let controller = WiltedBackgroundSettingsController(
            preferences: WiltedMacTestPreferences.ephemeral(),
            service: service,
            history: WiltedBackgroundHistory(directory: wiltedTemporaryDirectory("background-readiness-status"))
        )
        service.ready = false
        await controller.setEnabled(true)
        XCTAssertTrue(controller.optedIn)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(controller.statusMessage.contains("Reopen Wilted"))
        service.ready = true
        controller.refresh()
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(controller.statusMessage.contains("After Quit is on"))
        XCTAssertEqual(service.enableCalls, 1)
    }

    func testApprovalAndRegistrationFailureStayActionableWithoutRawErrors() async throws {
        let preferences = WiltedMacTestPreferences.ephemeral()
        let directory = wiltedTemporaryDirectory("background-settings-approval")
        let history = WiltedBackgroundHistory(directory: directory)
        let pending = WiltedBackgroundServiceFake(status: .requiresApproval)
        let controller = WiltedBackgroundSettingsController(preferences: preferences, service: pending, history: history)

        await controller.setEnabled(true)

        XCTAssertTrue(preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey))
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(controller.statusMessage.contains("approve it"))
        XCTAssertTrue(controller.canOpenLoginItems)
        controller.openLoginItems()
        XCTAssertEqual(pending.openLoginItemsCalls, 1)

        let failingPreferences = WiltedMacTestPreferences.ephemeral()
        let failure = WiltedBackgroundServiceFake(status: .notRegistered)
        failure.enableError = WiltedBackgroundServiceFakeFailure.rawDiagnostic
        let failedController = WiltedBackgroundSettingsController(
            preferences: failingPreferences, service: failure,
            history: WiltedBackgroundHistory(directory: directory)
        )
        await failedController.setEnabled(true)

        XCTAssertFalse(failingPreferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey))
        XCTAssertTrue(failedController.changeMessage?.contains("could not enable") == true)
        XCTAssertFalse(failedController.changeMessage?.contains("rawDiagnostic") == true)
        XCTAssertEqual(failure.enableCalls, 1)
    }

    func testDisablingRevokesConsentAndKeepsHistoryVisibleAfterReload() async throws {
        let directory = wiltedTemporaryDirectory("background-settings-disabled-history")
        let history = WiltedBackgroundHistory(directory: directory)
        let event = WiltedBackgroundHistory.Event(
            kind: .report, title: "Daily report", startedAt: Date(),
            finishedAt: Date().addingTimeInterval(90), outcome: .failed, reason: .noReport
        )
        try history.record(event)
        let preferences = WiltedMacTestPreferences.ephemeral()
        preferences.set(true, forKey: WiltedBackgroundService.consentPreferenceKey)
        let service = WiltedBackgroundServiceFake(status: .enabled)
        let controller = WiltedBackgroundSettingsController(preferences: preferences, service: service, history: history)

        await controller.setEnabled(false)

        XCTAssertFalse(preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey))
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.events.map(\.id), [event.id])
        XCTAssertEqual(service.disableCalls, 1)
        let reopened = WiltedBackgroundSettingsController(
            preferences: preferences, service: service, history: WiltedBackgroundHistory(directory: directory)
        )
        XCTAssertFalse(reopened.optedIn)
        XCTAssertEqual(reopened.events.map(\.id), [event.id])
    }

    func testHistoryCanExpandPastTheCompactFiveRowPreview() throws {
        let history = WiltedBackgroundHistory(directory: wiltedTemporaryDirectory("background-history-expand"))
        let now = Date()
        for day in 0..<8 {
            try history.record(.init(
                kind: .episode, title: "Episode \(day)",
                startedAt: now.addingTimeInterval(TimeInterval(-day * 86_400)), outcome: .completed
            ))
        }
        let service = WiltedBackgroundServiceFake(status: .notRegistered)
        let controller = WiltedBackgroundSettingsController(
            preferences: WiltedMacTestPreferences.ephemeral(), service: service, history: history
        )

        XCTAssertEqual(controller.visibleEvents.count, 5)
        controller.toggleHistoryExpansion()
        XCTAssertTrue(controller.showsAllHistory)
        XCTAssertEqual(controller.visibleEvents.count, 8)
        controller.toggleHistoryExpansion()
        XCTAssertFalse(controller.showsAllHistory)
        XCTAssertEqual(controller.visibleEvents.count, 5)
        XCTAssertEqual(controller.events.count, 8, "collapsing the view must not delete saved activity")
    }

    func testFailedDisableShowsRecoveryAndHistoryReadErrorsStayContained() async throws {
        let directory = wiltedTemporaryDirectory("background-settings-disable-failure")
        let preferences = WiltedMacTestPreferences.ephemeral()
        preferences.set(true, forKey: WiltedBackgroundService.consentPreferenceKey)
        let service = WiltedBackgroundServiceFake(status: .enabled)
        service.disableError = WiltedBackgroundServiceFakeFailure.rawDiagnostic
        let controller = WiltedBackgroundSettingsController(
            preferences: preferences, service: service, history: WiltedBackgroundHistory(directory: directory)
        )

        await controller.setEnabled(false)

        XCTAssertFalse(preferences.bool(forKey: WiltedBackgroundService.consentPreferenceKey))
        XCTAssertTrue(controller.statusMessage.contains("After Quit is off"))
        XCTAssertTrue(controller.statusMessage.contains("remains registered"))
        XCTAssertTrue(controller.canOpenLoginItems)
        XCTAssertFalse(controller.changeMessage?.contains("rawDiagnostic") == true)

        let corrupt = directory.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: corrupt.appendingPathComponent("background-processing-history.json"))
        let unreadable = WiltedBackgroundSettingsController(
            preferences: preferences, service: service, history: WiltedBackgroundHistory(directory: corrupt)
        )
        XCTAssertTrue(unreadable.historyIsUnavailable)
        XCTAssertTrue(unreadable.events.isEmpty)
        XCTAssertTrue(unreadable.historyErrorMessage?.contains("saved records were left untouched") == true)
    }

    func testProcessingSettingsRenderCompactLightAndDarkWithVisualEvidence() async throws {
        let directory = wiltedTemporaryDirectory("background-settings-render")
        let model = await WiltedMacHeadless.model(
            self, ["--wilted-ui-fixture-ready"], suffix: "background-settings-model"
        )
        model.settingsSection = .preparing
        let settings = WiltedMacSettingsView(model: model)
        settings.processingPolicyBinding.wrappedValue = "Off-peak"
        let reportTime = try XCTUnwrap(WiltedAutomationLocalTime(hour: 7, minute: 15))
        model.updateAutomationSettings { current in
            current.updatingReports { $0.reportEnabled = true; $0.reportTime = reportTime }
        }
        let history = WiltedBackgroundHistory(directory: directory)
        try history.record(.init(
            kind: .episode, title: "Field Notes", startedAt: Date(), finishedAt: Date().addingTimeInterval(130),
            outcome: .completed, afterQuit: true
        ))
        for (appearance, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let service = WiltedBackgroundServiceFake(status: .notRegistered)
            let size = CGSize(width: 520, height: 430)
            let view = WiltedSettingsCard(title: "Processing") {
                WiltedBackgroundSettingsView(model: model, service: service, history: history)
            }
            .padding(WiltedTheme.Spacing.medium)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(WiltedTheme.color(.page, scheme: scheme))
            .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: AnyView(view))
            host.frame = NSRect(origin: .zero, size: size)
            let window = WiltedMacHeadless.offscreenWindow(hosting: host)
            defer { withExtendedLifetime(window) {} }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let bitmap = try WiltedMacHeadless.snapshot(of: host)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "\(Self.renderEvidencePrefix)-\(appearance)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let text = try WiltedMacHeadless.recognizedText(in: host).joined(separator: " ")
            for label in ["Run after quitting Wilted", "Saved times", "Off-peak On", "Daily report On",
                          "Recent activity", "Field Notes", "After Quit", "Finished"] {
                XCTAssertTrue(text.localizedCaseInsensitiveContains(label), "\(appearance): \(text)")
            }
        }
        await model.close()
    }
}

@MainActor
private final class WiltedBackgroundServiceFake: WiltedBackgroundServiceClient {
    private(set) var serviceStatus: WiltedBackgroundService.Status
    private(set) var enableCalls = 0
    private(set) var disableCalls = 0
    private(set) var openLoginItemsCalls = 0
    var enableError: Error?
    var disableError: Error?
    var ready = true
    var clockCurrent = true

    init(status: WiltedBackgroundService.Status) { serviceStatus = status }

    func status() -> WiltedBackgroundService.Status { serviceStatus }
    var clockIsCurrent: Bool { clockCurrent }

    func isEnabled(preferences: UserDefaults) -> Bool {
        ready && WiltedBackgroundService.isEnabled(preferences: preferences, status: serviceStatus)
    }

    func setEnabled(
        _ enabled: Bool, preferences: UserDefaults
    ) async throws -> WiltedBackgroundService.Status {
        if enabled {
            enableCalls += 1
            if let enableError { throw enableError }
            preferences.set(true, forKey: WiltedBackgroundService.consentPreferenceKey)
        } else {
            disableCalls += 1
            preferences.set(false, forKey: WiltedBackgroundService.consentPreferenceKey)
            if let disableError { throw disableError }
            serviceStatus = .notRegistered
        }
        return serviceStatus
    }

    func openLoginItems() { openLoginItemsCalls += 1 }
}

private enum WiltedBackgroundServiceFakeFailure: Error { case rawDiagnostic }
