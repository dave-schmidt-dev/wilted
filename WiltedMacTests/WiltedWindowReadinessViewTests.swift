import SwiftUI
import AppKit
import XCTest
@testable import WiltedMac

/// The Preparing page's Next window card: the restored stored result, Check
/// now with force-refresh, the failure-alert opt-in and its one-notification
/// rule across the app, the helper and relaunches, and the rendered check
/// list with each problem's fix.
@MainActor
final class WiltedWindowReadinessViewTests: XCTestCase {
    private typealias Readiness = WiltedWindowReadiness
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Presentation

    func testHeadlineCountsProblemsAndOnlyProblemsCarryTheirReasonAndFix() {
        let result = Readiness.Result(
            binding: makeBinding(), startedAt: base, finishedAt: base,
            checks: [
                .init(id: "helper", title: "After-Quit helper", status: .ready,
                      reason: "The after-Quit helper is off.", fix: nil),
                .init(id: "speech-service", title: "Speech service", status: .failed,
                      reason: "The speech service is not running.",
                      fix: "Start the Wilted speech service, then check again."),
                .init(id: "ffmpeg", title: "FFmpeg", status: .warning,
                      reason: "FFmpeg is an older build.", fix: "Update FFmpeg, then check again.")
            ]
        )
        XCTAssertEqual(WiltedWindowReadinessPresentation.headline(for: result), "Next window: 2 problems")

        let rows = WiltedWindowReadinessPresentation.rows(for: result)
        XCTAssertEqual(rows.map(\.id), ["helper", "speech-service", "ffmpeg"])
        XCTAssertNil(rows[0].reason, "a ready check's note stays quiet")
        XCTAssertNil(rows[0].fix)
        XCTAssertEqual(rows[1].statusLabel, "Failed")
        XCTAssertEqual(rows[1].reason, "The speech service is not running.")
        XCTAssertEqual(rows[1].fix, "Start the Wilted speech service, then check again.")
        XCTAssertEqual(rows[2].statusLabel, "Warning")
        XCTAssertEqual(WiltedWindowReadinessPresentation.tone(for: result), .failure)
        XCTAssertTrue(WiltedWindowReadinessPresentation.lastCheckedLabel(at: base).hasPrefix("Last checked "))

        let ready = Readiness.Result(binding: makeBinding(), startedAt: base, finishedAt: base, checks: [
            .init(id: "helper", title: "After-Quit helper", status: .ready, reason: nil, fix: nil)
        ])
        XCTAssertEqual(WiltedWindowReadinessPresentation.headline(for: ready), "Next window: ready")
        XCTAssertEqual(WiltedWindowReadinessPresentation.tone(for: ready), .positive)
    }

    // MARK: Alerts

    func testScheduledFailureAlertsOnceNamingTheFirstProblemAndStaysQuietOnRepeat() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-once")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let coordinator = makeAlertCoordinator(directory: directory, notifier: notifier, overrides: [
            "helper": .warning("The helper has not confirmed this build.", fix: "Open Wilted once."),
            "speech-service": .failed(
                "The speech service is not running.",
                fix: "Start the Wilted speech service, then check again."
            )
        ])
        let settings = makeSettings(window: nil)
        await notifier.setAlertsEnabled(true)

        let firstResult = await coordinator.runBeforeWindow(opening: base, settings: settings, now: base)
        let first = try XCTUnwrap(firstResult)
        XCTAssertEqual(first.status, .failed)
        // The same scheduled check delivered again, then the next opening's.
        _ = await coordinator.runBeforeWindow(opening: base, settings: settings, now: base)
        let nextDay = base.addingTimeInterval(86_400)
        _ = await coordinator.runBeforeWindow(opening: nextDay, settings: settings, now: nextDay)

        XCTAssertEqual(log.posts.count, 1, "two consecutive failed checks post exactly one notification")
        XCTAssertEqual(
            log.posts.first,
            "Speech service is not ready: The speech service is not running. "
                + "Start the Wilted speech service, then check again.",
            "the notification names the first failed problem, not the earlier warning"
        )
    }

    func testAlertsPostOnlyWhileNotificationPermissionIsGranted() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-granted")
        let log = ReadinessSinkLog()
        log.setGranted(false)
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let overrides: [String: Readiness.Outcome] = [
            "worker": .failed(
                "The speech helper is not ready.",
                fix: "Open Settings > Tools & Models and finish the setup."
            )
        ]
        let settings = makeSettings(window: nil)
        await notifier.setAlertsEnabled(true)
        XCTAssertEqual(log.requestCount, 1, "the toggle asks once")

        // A second instance stands in for the after-Quit helper: the same
        // stored opt-in, no permission request, and no post while denied.
        let helper = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let helperCoordinator = makeAlertCoordinator(directory: directory, notifier: helper, overrides: overrides)
        _ = await helperCoordinator.runBeforeWindow(opening: base, settings: settings, now: base)
        XCTAssertEqual(log.posts.count, 0, "no notification while permission is denied")
        XCTAssertEqual(log.requestCount, 1, "neither the helper nor a scheduled check asks for permission")

        // Granting later lets the same persistent failure alert.
        log.setGranted(true)
        let nextDay = base.addingTimeInterval(86_400)
        _ = await helperCoordinator.runBeforeWindow(opening: nextDay, settings: settings, now: nextDay)
        XCTAssertEqual(log.posts.count, 1, "the helper posts once permission is granted")
    }

    func testAlertsRequireTheOptInAndTheChoiceSurvivesRelaunch() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-optin")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let coordinator = makeAlertCoordinator(directory: directory, notifier: notifier, overrides: [
            "ffmpeg": .failed("FFmpeg was not found.", fix: "Install FFmpeg, then check again.")
        ])
        let settings = makeSettings(window: nil)

        // Off by default: a failed scheduled check posts nothing.
        await notifier.reload()
        XCTAssertFalse(notifier.isEnabled)
        _ = await coordinator.runBeforeWindow(opening: base, settings: settings, now: base)
        XCTAssertEqual(log.posts.count, 0)

        await notifier.setAlertsEnabled(true)
        let nextDay = base.addingTimeInterval(86_400)
        _ = await coordinator.runBeforeWindow(opening: nextDay, settings: settings, now: nextDay)
        XCTAssertEqual(log.posts.count, 1)

        // A relaunched process reads the same saved choice without asking.
        let reopened = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        await reopened.reload()
        XCTAssertTrue(reopened.isEnabled)
        XCTAssertEqual(log.requestCount, 1, "only the toggle ever asks")

        log.setGranted(false)
        await reopened.reload()
        XCTAssertTrue(reopened.isDenied, "reload reflects the current system permission without asking")
        XCTAssertEqual(log.requestCount, 1, "reading permission never prompts")
    }

    func testTurningAlertsOnWhileDeniedKeepsTheChoiceAndSaysSo() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-denied")
        let log = ReadinessSinkLog()
        log.setGranted(false)
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)

        await notifier.setAlertsEnabled(true)
        XCTAssertTrue(notifier.isEnabled, "the choice persists even when permission is denied")
        XCTAssertTrue(notifier.isDenied)
        XCTAssertEqual(log.requestCount, 1)

        let reopened = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        await reopened.reload()
        XCTAssertTrue(reopened.isEnabled)
        XCTAssertTrue(reopened.isDenied, "a reopened page reports the current denial")
        XCTAssertEqual(log.requestCount, 1, "reload does not prompt")

        await notifier.setAlertsEnabled(false)
        XCTAssertFalse(notifier.isEnabled)
        XCTAssertFalse(notifier.isDenied)
        await reopened.reload()
        XCTAssertFalse(reopened.isEnabled, "the persisted off choice survives reload")
    }

    func testConcurrentOptOutCannotBeOverwrittenByLatePermissionResult() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-choice-race")
        let gate = ReleaseGate()
        let requests = RunLog()
        let sink = WiltedReadinessNotificationSink(
            isAuthorized: { true },
            requestAuthorization: {
                requests.hit("request")
                await gate.wait()
                return true
            },
            post: { _, _ in }
        )
        let notifier = WiltedReadinessNotifier(directory: directory, sink: sink)
        let enabling = Task { await notifier.setAlertsEnabled(true) }
        try await waitUntil { requests.count("request") == 1 }

        await notifier.setAlertsEnabled(false)
        gate.release()
        await enabling.value
        await notifier.reload()

        XCTAssertFalse(notifier.isEnabled, "the later off choice remains authoritative")
        XCTAssertFalse(notifier.isUpdating)
        XCTAssertEqual(requests.count("request"), 1, "only enabling asks for permission")
    }

    func testRecoveryLetsTheNextFailureAlertAgain() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-recovery")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let box = MutableOutcome()
        box.set(.failed("The speech service is not running.", fix: "Start the Wilted speech service, then check again."))
        let coordinator = WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(
                for: mode, probes: self.probes(one: "speech-service") { box.current }
            ) },
            notifier: notifier
        )
        let settings = makeSettings(window: nil)
        await notifier.setAlertsEnabled(true)

        _ = await coordinator.runBeforeWindow(opening: base, settings: settings, now: base)
        XCTAssertEqual(log.posts.count, 1)

        await notifier.setAlertsEnabled(false)
        await notifier.setAlertsEnabled(true)
        _ = await coordinator.runBeforeWindow(
            opening: base.addingTimeInterval(86_400), settings: settings, now: base
        )
        XCTAssertEqual(log.posts.count, 1, "toggling alerts does not restart the failure streak")

        box.set(.failed("A different speech-service failure.", fix: "Restart the Wilted speech service."))
        _ = await coordinator.runBeforeWindow(
            opening: base.addingTimeInterval(2 * 86_400), settings: settings, now: base
        )
        XCTAssertEqual(log.posts.count, 1, "a changed reason does not create another alert in one failure streak")

        box.set(.ready())
        _ = await coordinator.runBeforeWindow(
            opening: base.addingTimeInterval(3 * 86_400), settings: settings, now: base
        )
        XCTAssertEqual(log.posts.count, 1, "a ready check posts nothing and clears the failure state")
        box.set(.failed("The speech service is not running.", fix: "Start the Wilted speech service, then check again."))
        _ = await coordinator.runBeforeWindow(
            opening: base.addingTimeInterval(4 * 86_400), settings: settings, now: base
        )
        XCTAssertEqual(log.posts.count, 2, "a ready check ends the streak and lets a later failure alert")
    }

    func testAManualCheckRerunsTheProbesWithoutPostingAndDoesNotSuppressTheScheduledAlert() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-manual")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let box = MutableOutcome()
        let counter = RunLog()
        let coordinator = WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(
                for: mode, probes: self.probes(one: "speech-service", counting: counter) { box.current }
            ) },
            notifier: notifier
        )
        let settings = makeSettings(window: nil)
        await notifier.setAlertsEnabled(true)

        box.set(.ready())
        _ = await coordinator.runBeforeWindow(opening: base, settings: settings, now: base)
        XCTAssertEqual(counter.count("speech-service"), 1)
        XCTAssertEqual(log.posts.count, 0)

        // The situation changed; Check now reruns the probes despite the
        // stored result, and never posts.
        box.set(.failed("The speech service is not running.", fix: "Start the Wilted speech service, then check again."))
        let manualResult = await coordinator.refreshNow(opening: base, settings: settings)
        let manual = try XCTUnwrap(manualResult)
        XCTAssertEqual(manual.status, .failed)
        XCTAssertEqual(counter.count("speech-service"), 2, "Check now forces a fresh run")
        XCTAssertEqual(log.posts.count, 0, "a manual check never posts")
        let restoredManual = await coordinator.storedResult(opening: base, settings: settings)
        XCTAssertEqual(
            restoredManual, manual,
            "the fresh manual result remains available after Settings reopens"
        )

        // The scheduled preflight probes again and uses its own fresh result.
        box.set(.failed("The speech service became unreachable again.", fix: "Restart the service, then check again."))
        let scheduled = await coordinator.runBeforeWindow(opening: base, settings: settings, now: base)
        XCTAssertEqual(counter.count("speech-service"), 3, "the scheduled check does not reuse the manual result")
        XCTAssertEqual(scheduled?.checks.first(where: { $0.id == "speech-service" })?.reason,
                       "The speech service became unreachable again.")
        XCTAssertEqual(log.posts.count, 1)
    }

    func testAppAndHelperShareOneScheduledFlightAndOneFailureAlert() async throws {
        let directory = wiltedTemporaryDirectory("readiness-concurrent-processes")
        let log = ReadinessSinkLog()
        let appNotifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let helperNotifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        await appNotifier.setAlertsEnabled(true)
        let gate = ReleaseGate()
        let counter = RunLog()
        let makeChecks: WiltedWindowReadinessCoordinator.CheckFactory = { mode, _ in
            Readiness.checks(for: mode, probes: self.probes(one: "ffmpeg", counting: counter) {
                await gate.wait()
                return .failed("FFmpeg was not found.", fix: "Install FFmpeg, then check again.")
            })
        }
        let app = WiltedWindowReadinessCoordinator(
            directory: directory, makeChecks: makeChecks, notifier: appNotifier
        )
        let helper = WiltedWindowReadinessCoordinator(
            directory: directory, makeChecks: makeChecks, notifier: helperNotifier
        )
        let settings = makeSettings(window: nil)
        let appRun = Task { await app.runBeforeWindow(opening: base, settings: settings, now: base) }
        let helperRun = Task { await helper.runBeforeWindow(opening: base, settings: settings, now: base) }

        try await waitUntil { counter.count("ffmpeg") == 1 }
        gate.release()
        let appResult = await appRun.value
        let helperResult = await helperRun.value

        XCTAssertEqual(counter.count("ffmpeg"), 1, "the app and helper share one scheduled probe run")
        XCTAssertEqual(appResult, helperResult)
        XCTAssertEqual(log.posts.count, 1, "both processes still claim only one failure alert")
    }

    func testAMissedCheckAtTheOpeningAlertsToo() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-missed")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let coordinator = makeAlertCoordinator(directory: directory, notifier: notifier, overrides: [
            "ffmpeg": .failed("FFmpeg was not found.", fix: "Install FFmpeg, then check again.")
        ])
        let settings = makeSettings(window: nil)
        await notifier.setAlertsEnabled(true)

        // No pre-window run happened; the opening's own check still alerts.
        let openingResult = await coordinator.ensureForOpening(
            opening: base, settings: settings, now: base, isStillCurrent: { true }
        )
        let result = try XCTUnwrap(openingResult)
        XCTAssertEqual(result.status, .failed)
        XCTAssertEqual(log.posts.count, 1)
    }

    func testAStaleOpeningNeverAlertsThroughEnsureForOpening() async throws {
        let directory = wiltedTemporaryDirectory("readiness-alert-stale")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let coordinator = makeAlertCoordinator(directory: directory, notifier: notifier, overrides: [
            "ffmpeg": .failed("FFmpeg was not found.", fix: "Install FFmpeg, then check again.")
        ])
        let settings = makeSettings(window: nil)
        await notifier.setAlertsEnabled(true)

        _ = await coordinator.ensureForOpening(
            opening: base, settings: settings, now: base, isStillCurrent: { false }
        )
        XCTAssertEqual(log.posts.count, 0, "an opening that is no longer current does not alert")
    }

    // MARK: Controller

    func testCheckNowShowsFreshResultsAndARestoredReopenMatches() async throws {
        let directory = wiltedTemporaryDirectory("readiness-controller-check")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let box = MutableOutcome()
        let coordinator = WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(
                for: mode, probes: self.probes(one: "ffmpeg") { box.current }
            ) },
            notifier: notifier
        )
        let source = SettingsSource(settings: makeSettings(window: try makeWindow(startHour: 3, endHour: 5)),
                                    now: try localDate(hour: 1, minute: 0))
        let controller = WiltedWindowReadinessController(
            coordinator: coordinator, settings: { source.settings }, now: { source.now }, notifier: notifier
        )

        await controller.refresh()
        XCTAssertEqual(controller.opening, try localDate(hour: 3, minute: 0))
        XCTAssertNil(controller.result, "nothing was checked yet")

        box.set(.failed("FFmpeg was not found.", fix: "Install FFmpeg (brew install ffmpeg), then check again."))
        await controller.checkNow()
        XCTAssertEqual(controller.result?.status, .failed, "Check now shows the fresh result")
        XCTAssertEqual(log.posts.count, 0, "Check now does not post")

        // Reopening the page restores the matching stored result.
        let reopened = WiltedWindowReadinessController(
            coordinator: coordinator, settings: { source.settings }, now: { source.now }, notifier: notifier
        )
        await reopened.refresh()
        XCTAssertEqual(reopened.result, controller.result)
    }

    func testResultsForAStaleOpeningOrConfigurationAreNeverShown() async throws {
        let directory = wiltedTemporaryDirectory("readiness-controller-stale")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let coordinator = WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(for: mode, probes: self.probes()) },
            notifier: notifier
        )
        let settings = makeSettings(window: try makeWindow(startHour: 3, endHour: 5))
        let source = SettingsSource(settings: settings, now: try localDate(hour: 1, minute: 0))
        let controller = WiltedWindowReadinessController(
            coordinator: coordinator, settings: { source.settings }, now: { source.now }, notifier: notifier
        )

        // A stored result exists for today's 3:00 opening.
        let opening = try localDate(hour: 3, minute: 0)
        try await WiltedWindowReadinessStore(directory: directory).save(Readiness.Result(
            binding: coordinator.binding(opening: opening, settings: settings),
            startedAt: base, finishedAt: base, checks: []
        ))
        await controller.refresh()
        XCTAssertEqual(controller.result?.binding, coordinator.binding(opening: opening, settings: settings))

        // The configuration changes: the old result never shows.
        source.settings = settings.settingTranscriptionModel(.cohere2BQ4)
        await controller.refresh()
        XCTAssertNil(controller.result, "a result for an edited configuration never shows")

        // Back to the saved configuration, but the opening has passed: the
        // next opening is a different one and nothing shows until checked.
        source.settings = settings
        source.now = try localDate(hour: 4, minute: 0)
        await controller.refresh()
        XCTAssertEqual(controller.opening, opening.addingTimeInterval(86_400))
        XCTAssertNil(controller.result, "a stored result for a past opening never shows for the next one")
    }

    func testAConfigurationEditedMidCheckNeverShowsItsFinishedResult() async throws {
        let directory = wiltedTemporaryDirectory("readiness-controller-midcheck")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        let gate = ReleaseGate()
        let coordinator = WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(
                for: mode, probes: self.probes(one: "ffmpeg") {
                    await gate.wait()
                    return .ready()
                }
            ) },
            notifier: notifier
        )
        let settings = makeSettings(window: try makeWindow(startHour: 3, endHour: 5))
        let source = SettingsSource(settings: settings, now: try localDate(hour: 1, minute: 0))
        let controller = WiltedWindowReadinessController(
            coordinator: coordinator, settings: { source.settings }, now: { source.now }, notifier: notifier
        )
        await controller.refresh()
        XCTAssertNotNil(controller.opening)

        let run = Task { await controller.checkNow() }
        try await waitUntil { coordinator.progress.isRunning }
        source.settings = settings.settingTranscriptionModel(.cohere2BQ4)
        gate.release()
        await run.value

        XCTAssertNil(controller.result, "the finished result is for a configuration that changed mid-check")
    }

    func testElapsedOpeningDuringCheckIsReplacedWhileSettingsIsOpen() async throws {
        let directory = wiltedTemporaryDirectory("readiness-controller-elapsed")
        let gate = ReleaseGate()
        let settings = makeSettings(window: try makeWindow(startHour: 3, endHour: 5))
        let source = SettingsSource(settings: settings, now: try localDate(hour: 1, minute: 0))
        let coordinator = WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(
                for: mode, probes: self.probes(one: "ffmpeg") {
                    await gate.wait()
                    return .failed("The check finished after the opening.", fix: "Check again.")
                }
            ) }
        )
        let controller = WiltedWindowReadinessController(
            coordinator: coordinator, settings: { source.settings }, now: { source.now }, notifier: nil
        )
        await controller.refresh()
        let elapsedOpening = try localDate(hour: 3, minute: 0)
        let check = Task { await controller.checkNow() }
        try await waitUntil { coordinator.progress.isRunning }
        source.now = try localDate(hour: 4, minute: 0)
        gate.release()
        await check.value

        XCTAssertNil(controller.result, "the result for an opening that elapsed during the check stays hidden")
        XCTAssertEqual(controller.opening, elapsedOpening.addingTimeInterval(86_400))
    }

    func testWithoutACoordinatorNothingShowsOrRuns() async throws {
        let notifier = WiltedReadinessNotifier(
            directory: wiltedTemporaryDirectory("readiness-controller-none"), sink: ReadinessSinkLog().sink
        )
        let controller = WiltedWindowReadinessController(
            coordinator: nil, settings: { self.makeSettings(window: nil) }, notifier: notifier
        )
        await controller.refresh()
        XCTAssertTrue(controller.isUnavailable)
        XCTAssertNil(controller.opening, "a manual processing policy has no opening")
        XCTAssertNil(controller.result)
        await controller.checkNow()
        XCTAssertNil(controller.result)
    }

    // MARK: Rendering

    func testRenderedNextWindowCardShowsTwoFailedChecksAndTheirFixes() async throws {
        let directory = wiltedTemporaryDirectory("readiness-render")
        let log = ReadinessSinkLog()
        let notifier = WiltedReadinessNotifier(directory: directory, sink: log.sink)
        await notifier.setAlertsEnabled(true)
        let overrides: [String: Readiness.Outcome] = [
            "speech-service": .failed(
                "The speech service is not running.",
                fix: "Start the Wilted speech service, then check again."
            ),
            "ffmpeg": .failed("FFmpeg was not found.", fix: "Install FFmpeg (brew install ffmpeg), then check again.")
        ]
        let coordinator = WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(for: mode, probes: self.probes(overrides)) },
            notifier: notifier
        )
        let settings = makeSettings(window: try makeWindow(startHour: 3, endHour: 5))
        let now = try localDate(hour: 1, minute: 0)
        let opening = try localDate(hour: 3, minute: 0)
        let result = await Readiness().run(
            Readiness.checks(for: .local, probes: probes(overrides)),
            binding: coordinator.binding(opening: opening, settings: settings)
        )
        try await WiltedWindowReadinessStore(directory: directory).save(result)
        XCTAssertEqual(result.status, .failed)

        let controller = WiltedWindowReadinessController(
            coordinator: coordinator, settings: { settings }, now: { now }, notifier: notifier
        )
        await controller.refresh()
        XCTAssertEqual(controller.result, result, "the stored result restores for the render")

        let view = WiltedWindowReadinessView(controller: controller)
            .padding(WiltedTheme.Spacing.medium)
            .frame(width: 520, height: 700, alignment: .topLeading)
            .background(WiltedTheme.color(.page, scheme: .light))

        log.setGranted(false)
        await controller.refresh()
        XCTAssertTrue(notifier.isDenied)
        let bitmap = try WiltedMacHeadless.render(view, size: CGSize(width: 568, height: 748))
        let attachment = XCTAttachment(
            data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
            uniformTypeIdentifier: "public.png"
        )
        attachment.name = "readiness-two-failures-and-fixes"
        attachment.lifetime = .keepAlways
        add(attachment)

        let text = try WiltedMacHeadless.recognizedText(view, size: CGSize(width: 568, height: 748))
            .joined(separator: " ")
        let folded = text.replacingOccurrences(of: " ", with: "").lowercased()
        XCTAssertTrue(folded.contains("nextwindow:2problems"), "the headline drew: \(text)")
        XCTAssertTrue(folded.contains("speechservice"), "the failed check's title drew: \(text)")
        XCTAssertEqual(
            folded.components(separatedBy: "failed").count - 1, 2,
            "exactly the two failed checks drew: \(text)"
        )
        XCTAssertTrue(folded.contains("startthewiltedspeechservice"), "the first fix drew: \(text)")
        XCTAssertTrue(folded.contains("installffmpeg"), "the second fix drew: \(text)")
        XCTAssertTrue(folded.contains("checknow"), "the Check now control drew: \(text)")
        XCTAssertTrue(folded.contains("lastchecked"), "the last-check time drew: \(text)")
        XCTAssertTrue(folded.contains("alertwhenthecheckfails"), "the alert opt-in drew: \(text)")
        XCTAssertTrue(folded.contains("notificationsareoffinsystemsettings"), "the current denial drew: \(text)")
    }

    // MARK: Fixtures

    private func makeBinding() -> Readiness.Binding {
        .init(opening: base, mode: .local, configDigest: "digest")
    }

    private func makeSettings(window: WiltedAutomationOffPeakWindow?) -> WiltedAutomationSettings {
        WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: window.map { .offPeak($0) } ?? .manual,
            transcriptPolicy: .bestAvailable, removeAds: true
        )
    }

    private func makeWindow(startHour: Int, endHour: Int) throws -> WiltedAutomationOffPeakWindow {
        try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(WiltedAutomationLocalTime(hour: startHour, minute: 0)),
            end: try XCTUnwrap(WiltedAutomationLocalTime(hour: endHour, minute: 0))
        ))
    }

    private func makeAlertCoordinator(
        directory: URL, notifier: WiltedReadinessNotifier, overrides: [String: Readiness.Outcome]
    ) -> WiltedWindowReadinessCoordinator {
        WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(for: mode, probes: self.probes(overrides)) },
            notifier: notifier
        )
    }

    /// Every check answers ready except the supplied overrides.
    private func probes(_ overrides: [String: Readiness.Outcome] = [:]) -> Readiness.Probes {
        func probe(_ id: String) -> @Sendable () async -> Readiness.Outcome {
            { overrides[id] ?? .ready() }
        }
        return .init(
            helper: probe("helper"), speechService: probe("speech-service"), models: probe("models"),
            worker: probe("worker"), ffmpeg: probe("ffmpeg"), labeller: probe("labeller")
        )
    }

    /// One check reads its outcome from `current`; the others stay ready.
    private func probes(
        one id: String,
        counting log: RunLog? = nil,
        _ current: @escaping @Sendable () async -> Readiness.Outcome
    ) -> Readiness.Probes {
        func probe(_ probeID: String) -> @Sendable () async -> Readiness.Outcome {
            {
                if probeID == id {
                    log?.hit(id)
                    return await current()
                }
                return .ready()
            }
        }
        return .init(
            helper: probe("helper"), speechService: probe("speech-service"), models: probe("models"),
            worker: probe("worker"), ffmpeg: probe("ffmpeg"), labeller: probe("labeller")
        )
    }

    /// Ordinary-minute local fixtures, kept away from DST transition dates.
    private func localDate(hour: Int, minute: Int) throws -> Date {
        let day = Date(timeIntervalSince1970: 1_768_478_400)
        return try XCTUnwrap(Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day))
    }

    private func waitUntil(
        _ predicate: @MainActor () throws -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for _ in 0..<400 {
            if try predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(try predicate(), file: file, line: line)
    }
}

/// Mutable automation settings and clock for the controller fixtures.
@MainActor
private final class SettingsSource {
    var settings: WiltedAutomationSettings
    var now: Date

    init(settings: WiltedAutomationSettings, now: Date) {
        self.settings = settings
        self.now = now
    }
}

/// Records permission requests and posted notifications; the granted answer
/// can be flipped mid-test.
private final class ReadinessSinkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var granted = true
    private var requests = 0
    private var posted: [String] = []

    var sink: WiltedReadinessNotificationSink {
        .init(
            isAuthorized: { [weak self] in self?.readGranted() ?? false },
            requestAuthorization: { [weak self] in
                self?.noteRequest()
                return self?.readGranted() ?? false
            },
            post: { [weak self] _, body in self?.notePost(body) }
        )
    }

    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return requests }
    var posts: [String] { lock.lock(); defer { lock.unlock() }; return posted }

    func setGranted(_ value: Bool) {
        lock.lock()
        granted = value
        lock.unlock()
    }

    private func readGranted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return granted
    }

    private func noteRequest() {
        lock.lock()
        requests += 1
        lock.unlock()
    }

    private func notePost(_ body: String) {
        lock.lock()
        posted.append(body)
        lock.unlock()
    }
}

/// One check outcome the test can change between runs.
private final class MutableOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: WiltedWindowReadiness.Outcome = .ready()

    func set(_ outcome: WiltedWindowReadiness.Outcome) {
        lock.lock()
        self.outcome = outcome
        lock.unlock()
    }

    var current: WiltedWindowReadiness.Outcome {
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }
}

/// A run counter for the probes, safe across check tasks.
private final class RunLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    func hit(_ id: String) {
        lock.lock()
        ids.append(id)
        lock.unlock()
    }

    func count(_ id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return ids.filter { $0 == id }.count
    }
}

/// Suspends checks until the test releases them without polling.
private final class ReleaseGate: @unchecked Sendable {
    private var continued = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let lock = NSLock()

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            guard !continued else {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        continued = true
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}
