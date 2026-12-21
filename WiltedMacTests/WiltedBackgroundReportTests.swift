import Foundation
import XCTest
import WiltedDomain
import WiltedLibrary
import WiltedProducer
@testable import WiltedMac

@MainActor
private final class ReportTestLocationManager: WiltedLocationManaging {
    var authorization: WiltedLocationAuthorization
    var onAuthorizationChange: (() -> Void)?
    var onFix: ((Double, Double) -> Void)?
    var onFailure: (() -> Void)?
    private(set) var fixRequests = 0
    private(set) var permissionRequests = 0
    var requestFix: (() -> Void)?

    init(_ authorization: WiltedLocationAuthorization) { self.authorization = authorization }
    func requestPermission() { permissionRequests += 1 }
    func requestOneFix() { fixRequests += 1; requestFix?() }
}

@MainActor
private final class ReportTestWiFi: WiltedWiFiPowerReading {
    var isPoweredOn = true
}

@MainActor
final class WiltedBackgroundReportTests: XCTestCase {
    func testDayClaimSurvivesReopenAndRejectsSameDayCollision() throws {
        let directory = wiltedTemporaryDirectory("report-claim")
        let now = Date()
        let day = MorningReportSchedule.dayKey(now, calendar: .current)
        let first = WiltedBackgroundReportClaims(directory: directory)
        XCTAssertTrue(try first.claim(dayKey: day, claimedAt: now, legacyDay: nil))

        let reopened = WiltedBackgroundReportClaims(directory: directory)
        XCTAssertEqual(try reopened.claimedDay(), day)
        XCTAssertFalse(try reopened.claim(dayKey: day, claimedAt: now, legacyDay: nil))
    }

    func testAuthorizedDelayedFixUsesMainActorCallbackWithoutPrompting() async throws {
        let manager = ReportTestLocationManager(.authorized)
        let provider = WiltedLocationProvider(manager: manager, wifi: ReportTestWiFi())
        let expected = WiltedCoordinates(latitude: 38.9, longitude: -77.0)
        manager.requestFix = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(25))
                manager.onFix?(38.9, -77.0)
            }
        }

        let location = await provider.reportCoordinates(timeout: .seconds(1))

        XCTAssertEqual(location, expected)
        XCTAssertEqual(manager.fixRequests, 1)
        XCTAssertEqual(manager.permissionRequests, 0)
    }

    func testOverlappingReportWaitersShareAndReceiveTheSameFix() async {
        let manager = ReportTestLocationManager(.authorized)
        let provider = WiltedLocationProvider(manager: manager, wifi: ReportTestWiFi())
        let expected = WiltedCoordinates(latitude: 38.9, longitude: -77.0)
        manager.requestFix = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(25))
                manager.onFix?(38.9, -77.0)
            }
        }

        let first = Task { await provider.reportCoordinates(timeout: .seconds(1)) }
        let second = Task { await provider.reportCoordinates(timeout: .seconds(1)) }
        let firstLocation = await first.value
        let secondLocation = await second.value

        XCTAssertEqual(firstLocation, expected)
        XCTAssertEqual(secondLocation, expected)
        XCTAssertEqual(manager.fixRequests, 1)
        XCTAssertEqual(manager.permissionRequests, 0)
    }

    func testTypedFallbackResolvesEveryWaiterWhileAnAuthorizedFixIsPending() async {
        let manager = ReportTestLocationManager(.authorized)
        let provider = WiltedLocationProvider(manager: manager, wifi: ReportTestWiFi())
        let typed = WiltedCoordinates(latitude: 38.9, longitude: -77.0)
        manager.requestFix = { }

        let first = Task { await provider.reportCoordinates(timeout: .seconds(1)) }
        while manager.fixRequests == 0 { await Task.yield() }
        let second = Task { await provider.reportCoordinates(timeout: .seconds(1)) }
        await Task.yield()
        provider.typedCoordinates = typed
        let firstLocation = await first.value
        let secondLocation = await second.value

        XCTAssertEqual(firstLocation, typed)
        XCTAssertEqual(secondLocation, typed)
        XCTAssertEqual(manager.fixRequests, 1)
        XCTAssertEqual(manager.permissionRequests, 0)
    }

    func testAlreadyLocatedFixRemainsPreferredToTypedFallback() async {
        let manager = ReportTestLocationManager(.authorized)
        let typed = WiltedCoordinates(latitude: 40.7, longitude: -74.0)
        let provider = WiltedLocationProvider(manager: manager, wifi: ReportTestWiFi())
        let located = WiltedCoordinates(latitude: 38.9, longitude: -77.0)
        manager.requestFix = { manager.onFix?(38.9, -77.0) }

        let first = await provider.reportCoordinates()
        provider.typedCoordinates = typed
        let second = await provider.reportCoordinates()

        XCTAssertEqual(first, located)
        XCTAssertEqual(second, located)
        XCTAssertEqual(manager.fixRequests, 1)
    }

    func testLocationTimeoutAndMissingAuthorizationNeverPrompt() async {
        let authorized = ReportTestLocationManager(.authorized)
        let waitingProvider = WiltedLocationProvider(manager: authorized, wifi: ReportTestWiFi())
        let timedOut = await waitingProvider.reportCoordinates(timeout: .milliseconds(15))
        XCTAssertNil(timedOut)
        XCTAssertEqual(waitingProvider.detail, .fixFailed)
        XCTAssertEqual(authorized.permissionRequests, 0)

        let undecided = ReportTestLocationManager(.notDetermined)
        let noPermissionProvider = WiltedLocationProvider(manager: undecided, wifi: ReportTestWiFi())
        let missingPermission = await noPermissionProvider.reportCoordinates()
        XCTAssertNil(missingPermission)
        XCTAssertEqual(undecided.fixRequests, 0)
        XCTAssertEqual(undecided.permissionRequests, 0)
    }

    func testAuthorizationLossWhileWaitingReturnsNoFixWithoutPrompting() async {
        let manager = ReportTestLocationManager(.authorized)
        let provider = WiltedLocationProvider(manager: manager, wifi: ReportTestWiFi())
        manager.requestFix = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(15))
                manager.authorization = .denied
                manager.onAuthorizationChange?()
            }
        }

        let location = await provider.reportCoordinates(timeout: .seconds(1))

        XCTAssertNil(location)
        XCTAssertEqual(provider.detail, .permissionDenied)
        XCTAssertEqual(manager.permissionRequests, 0)
    }

    func testQuitDrainLeavesAnUnstartedReportAvailableForTheNextOwner() async throws {
        let now = Date()
        let model = try reportModel("report-quit-handoff", now: now)
        let directory = model.libraryURL.deletingLastPathComponent()
        var builds = 0
        model.morningReport.syntheticBuilder = { _, _ in
            builds += 1
            return .published(itemID: try! ItemID(rawValue: "handoff-report"), title: "Helper report",
                              durationSeconds: 20, headlineCount: 1, retired: [])
        }
        model.stopAdmittingWorkForTermination()
        await model.morningReport.runScheduledReport(session: nil, now: now)
        await model.morningReport.buildNow(now: now)
        XCTAssertEqual(builds, 0)
        XCTAssertNil(try WiltedBackgroundReportClaims(directory: directory).claimedDay())
        XCTAssertTrue(try WiltedBackgroundHistory(directory: directory).load().isEmpty)

        model.resumeAdmittingWorkAfterCancelledTermination()
        let session = WiltedBackgroundSession(directory: directory, enabled: { true })
        await model.runBackgroundReportIfDue(session: session, now: now)
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(try session.history.load().map(\.outcome), [.completed])
    }

    func testForegroundAndHelperShareOneSuccessfulDailyReport() async throws {
        let now = Date()
        let model = try reportModel("report-shared-day", now: now)
        let controller = model.morningReport
        var builds = 0
        controller.syntheticBuilder = { _, _ in
            builds += 1
            return .published(itemID: try! ItemID(rawValue: "synthetic-report"), title: "Synthetic report",
                              durationSeconds: 20, headlineCount: 1, retired: [])
        }

        await controller.runScheduledReport(session: nil, now: now)
        let session = WiltedBackgroundSession(
            directory: model.libraryURL.deletingLastPathComponent(), enabled: { true })
        await model.runBackgroundReportIfDue(session: session, now: now)

        XCTAssertEqual(builds, 1)
        guard let event = try session.history.load().first(where: { $0.kind == .report }) else {
            return XCTFail("the foreground automatic report should be in history")
        }
        XCTAssertEqual(event.outcome, .completed)
        XCTAssertFalse(event.afterQuit)
        XCTAssertEqual(model.preferences.string(forKey: WiltedMorningReportController.lastRunPreferenceKey),
                       MorningReportSchedule.dayKey(now, calendar: .current))
    }

    func testHelperReportCompletesAndForegroundDoesNotReplayIt() async throws {
        let now = Date()
        let model = try reportModel("report-helper-day", now: now)
        var builds = 0
        model.morningReport.syntheticBuilder = { _, _ in
            builds += 1
            return .published(itemID: try! ItemID(rawValue: "helper-report"), title: "Helper report",
                              durationSeconds: 20, headlineCount: 1, retired: [])
        }
        let session = WiltedBackgroundSession(
            directory: model.libraryURL.deletingLastPathComponent(), enabled: { true })

        await model.runBackgroundReportIfDue(session: session, now: now)
        await model.morningReport.runScheduledReport(session: nil, now: now)

        XCTAssertEqual(builds, 1)
        guard let event = try session.history.load().first(where: { $0.kind == .report }) else {
            return XCTFail("the helper report should be recorded")
        }
        XCTAssertEqual(event.outcome, .completed)
        XCTAssertTrue(event.afterQuit)
    }

    func testFailedScheduledBuildIsClaimedAndRecordedOnce() async throws {
        let now = Date()
        let model = try reportModel("report-failed-day", now: now)
        model.morningReport.retryDelay = 0
        var builds = 0
        model.morningReport.syntheticBuilder = { _, _ in
            builds += 1
            return .skipped(reason: "No report published: the speech engine is not available.")
        }

        await model.morningReport.runScheduledReport(session: nil, now: now)
        await model.morningReport.runScheduledReport(session: nil, now: now)

        XCTAssertEqual(builds, 2, "a transient failure retries once and does not try a third time")
        guard case .notPublished = model.morningReport.state else {
            return XCTFail("two failures publish nothing, got \(model.morningReport.state)")
        }
        guard let event = try WiltedBackgroundHistory(
            directory: model.libraryURL.deletingLastPathComponent()).load().first(where: { $0.kind == .report }) else {
            return XCTFail("the failed automatic report should remain in history")
        }
        XCTAssertEqual(event.outcome, .failed)
        XCTAssertEqual(event.reason, .processingFailed)
        XCTAssertFalse(event.afterQuit)
    }

    func testScheduledReportRetriesSynthesisFailureOnceAndPublishesOneReport() async throws {
        let now = Date()
        let model = try reportModel("report-retry-synthesis", now: now)
        let controller = WiltedMorningReportController(model: model, now: { now })
        controller.retryDelay = 0
        var builds = 0
        var published = 0
        controller.syntheticBuilder = { _, _ in
            builds += 1
            if builds == 1 { throw ArticleNarrationError.synthesisFailed }
            published += 1
            return .published(itemID: try! ItemID(rawValue: "retried-report"), title: "Retried report",
                              durationSeconds: 20, headlineCount: 1, retired: [])
        }

        await controller.runScheduledReport(session: nil, now: now)

        XCTAssertEqual(builds, 2)
        XCTAssertEqual(published, 1, "the retry publishes one report for the day")
        XCTAssertEqual(controller.state, .published(title: "Retried report", at: now))
        let directory = model.libraryURL.deletingLastPathComponent()
        let events = try WiltedBackgroundHistory(directory: directory).load().filter { $0.kind == .report }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(try XCTUnwrap(events.first).outcome, .completed)
        let day = MorningReportSchedule.dayKey(now, calendar: .current)
        XCTAssertEqual(try WiltedBackgroundReportClaims(directory: directory).claimedDay(), day)
        XCTAssertEqual(model.preferences.string(forKey: WiltedMorningReportController.lastRunPreferenceKey), day)
    }

    func testRetryThatWouldStartAfterTheMissedRunWindowIsNotAttempted() async throws {
        let calendar = Calendar.current
        let scheduled = calendar.startOfDay(for: Date())
        let dueAt = scheduled.addingTimeInterval(60)
        let expiredAt = scheduled.addingTimeInterval(MorningReportSchedule.missedRunWindow + 60)
        let model = try reportModel("report-retry-window", now: dueAt)
        model.updateAutomationSettings { settings in
            settings.updatingReports { $0.reportTime = WiltedAutomationLocalTime(hour: 0, minute: 0)! }
        }
        var clock = dueAt
        let controller = WiltedMorningReportController(model: model, now: { clock })
        controller.retrySleep = { _ in clock = expiredAt }
        var builds = 0
        let failure = "No report published: the speech engine is not available."
        controller.syntheticBuilder = { _, _ in
            builds += 1
            return .skipped(reason: failure)
        }

        await controller.runScheduledReport(session: nil, now: dueAt)

        XCTAssertEqual(builds, 1)
        XCTAssertEqual(controller.state, .notPublished(reason: failure))
        let events = try WiltedBackgroundHistory(
            directory: model.libraryURL.deletingLastPathComponent()).load().filter { $0.kind == .report }
        XCTAssertEqual(events.map(\.outcome), [.failed])
    }

    func testBackgroundReportSkipsAndRecordsWhenRegistrationIsLost() async throws {
        let now = Date()
        let model = try reportModel("report-registration-lost", now: now)
        var builds = 0
        model.morningReport.syntheticBuilder = { _, _ in
            builds += 1
            return .published(itemID: try! ItemID(rawValue: "unexpected-report"), title: "Unexpected",
                              durationSeconds: 20, headlineCount: 1, retired: [])
        }
        let session = WiltedBackgroundSession(
            directory: model.libraryURL.deletingLastPathComponent(), enabled: { false })

        await model.runBackgroundReportIfDue(session: session, now: now)

        XCTAssertEqual(builds, 0)
        guard let event = try session.history.load().first(where: { $0.kind == .report }) else {
            return XCTFail("a report skipped after registration loss should remain visible")
        }
        XCTAssertEqual(event.outcome, .skipped)
        XCTAssertEqual(event.reason, .serviceUnavailable)
        XCTAssertTrue(event.afterQuit)
    }

    func testMissingReportInputsAreSkippedAndBuildNowStillRuns() async throws {
        let now = Date()
        let model = try reportModel("report-no-input", now: now)
        var builds = 0
        model.morningReport.syntheticBuilder = { _, _ in
            builds += 1
            if builds == 1 {
                return .skipped(reason: "No report built: no location is set, and no headline feeds are set up.")
            }
            return .published(itemID: try! ItemID(rawValue: "manual-report"), title: "Manual report",
                              durationSeconds: 20, headlineCount: 1, retired: [])
        }

        await model.morningReport.runScheduledReport(session: nil, now: now)
        await model.morningReport.buildNow(now: now)

        XCTAssertEqual(builds, 2, "Build now bypasses the automatic day claim")
        let events = try WiltedBackgroundHistory(
            directory: model.libraryURL.deletingLastPathComponent()).load().filter { $0.kind == .report }
        XCTAssertEqual(events.count, 1, "manual work is not recorded as an automatic run")
        XCTAssertEqual(events[0].outcome, .skipped)
        XCTAssertEqual(events[0].reason, .noReport)
    }

    func testColdHelperUsesSavedLocationWithoutStartingBulletinsOrRequestingPermission() async throws {
        let now = Date()
        let model = try reportModel("report-saved-fallback", now: now)
        model.automationSettings = model.automationSettings.updatingReports {
            $0.typedLatitude = 38.9
            $0.typedLongitude = -77.0
        }
        let manager = ReportTestLocationManager(.notDetermined)
        let provider = WiltedLocationProvider(manager: manager, wifi: ReportTestWiFi())
        let controller = WiltedMorningReportController(model: model, location: provider, now: { now })
        let directory = model.libraryURL.deletingLastPathComponent()
        let session = WiltedBackgroundSession(directory: directory, enabled: { true })
        var received: WiltedCoordinates?
        controller.syntheticBuilder = { _, location in
            received = location
            return .published(itemID: try! ItemID(rawValue: "typed-report"), title: "Report",
                              durationSeconds: 20, headlineCount: 0, retired: [])
        }
        await controller.runScheduledReport(session: session, now: now)
        XCTAssertEqual(received, WiltedCoordinates(latitude: 38.9, longitude: -77.0))
        XCTAssertEqual(manager.permissionRequests, 0)
        XCTAssertEqual(manager.fixRequests, 0)
        XCTAssertFalse(model.bulletinHub.producerIsRunning)
        XCTAssertEqual(try session.history.load().first?.outcome, .completed)
    }

    func testLocationWaitRechecksTheTwoHourDeadlineBeforeBuilding() async throws {
        let calendar = Calendar.current
        let scheduled = calendar.startOfDay(for: Date())
        let dueAt = scheduled.addingTimeInterval(60)
        let expiredAt = scheduled.addingTimeInterval(MorningReportSchedule.missedRunWindow + 1)
        let model = try reportModel("report-expired-location", now: dueAt)
        model.updateAutomationSettings { settings in
            settings.updatingReports { $0.reportTime = WiltedAutomationLocalTime(hour: 0, minute: 0)! }
        }
        var clock = dueAt
        let manager = ReportTestLocationManager(.authorized)
        let provider = WiltedLocationProvider(manager: manager, wifi: ReportTestWiFi())
        manager.requestFix = {
            clock = expiredAt
            manager.onFix?(38.9, -77.0)
        }
        let controller = WiltedMorningReportController(model: model, location: provider, now: { clock })
        var builds = 0
        controller.syntheticBuilder = { _, _ in
            builds += 1
            return .published(itemID: try! ItemID(rawValue: "too-late-report"), title: "Late report",
                              durationSeconds: 20, headlineCount: 1, retired: [])
        }

        await controller.runScheduledReport(session: nil, now: dueAt)

        XCTAssertEqual(builds, 0)
        let event = try XCTUnwrap(WiltedBackgroundHistory(
            directory: model.libraryURL.deletingLastPathComponent()).load().first(where: { $0.kind == .report }))
        XCTAssertEqual(event.outcome, .skipped)
        XCTAssertEqual(event.reason, .expired)
    }

    private func reportModel(_ suffix: String, now: Date) throws -> WiltedMacModel {
        let directory = wiltedTemporaryDirectory(suffix)
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"], stateDirectoryOverride: directory,
            preferences: WiltedMacTestPreferences.ephemeral())
        let location = WiltedLocationProvider(
            manager: ReportTestLocationManager(.notDetermined), wifi: ReportTestWiFi()
        )
        model.installBulletinHubForTesting(WiltedMacBulletinHub(model: model, location: location))
        let components = Calendar.current.dateComponents([.hour, .minute], from: now)
        model.updateAutomationSettings { settings in
            settings.updatingReports {
                $0.reportEnabled = true
                $0.reportTime = WiltedAutomationLocalTime(
                    hour: components.hour ?? 7, minute: components.minute ?? 0)!
            }
        }
        model.store = try LocalLibraryStore(url: model.libraryURL)
        addTeardownBlock { await model.close() }
        return model
    }
}
