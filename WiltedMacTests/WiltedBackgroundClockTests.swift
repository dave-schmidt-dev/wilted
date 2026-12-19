import AppKit
import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedBackgroundClockTests: XCTestCase {
    private var savedSettings = WiltedAutomationSettings.defaults

    func testStartupOutsideOpeningMinuteDoesNotBackfill() throws {
        let calendar = Calendar.current
        let now = try localDate(hour: 1, minute: 8, second: 0)
        let window = try makeWindow(startHour: 1, startMinute: 2, endHour: 3, endMinute: 0)
        let current = makeSettings(window: window)
        let timer = WiltedScheduleClockTimerFake()
        let clock = WiltedScheduleClock(
            settings: { current }, fire: { _ in XCTFail("startup must not backfill an old opening") },
            now: { now }, timer: timer,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter()
        )

        clock.start()
        XCTAssertGreaterThan(try XCTUnwrap(clock.nextDeadline), now)
        XCTAssertEqual(
            clock.nextDeadline,
            WiltedOffPeakSchedule.nextOpening(for: window, after: now, calendar: calendar)
        )
        clock.stop()
    }

    func testSettingsInvalidationRearmsOnlyWhenScheduleChanges() throws {
        let now = try localDate(hour: 1, minute: 0, second: 10)
        let first = try makeWindow(startHour: 1, startMinute: 4, endHour: 3, endMinute: 0)
        savedSettings = makeSettings(window: first)
        let timer = WiltedScheduleClockTimerFake()
        var receiptCount = 0
        let clock = WiltedScheduleClock(
            settings: { self.savedSettings }, fire: { _ in XCTFail("no event is due") },
            now: { now }, timer: timer,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter(),
            deadlineDidChange: { _, _ in receiptCount += 1 }
        )
        clock.start()
        let originalDeadline = try XCTUnwrap(clock.nextDeadline)
        XCTAssertEqual(receiptCount, 1)

        savedSettings = makeSettings(window: try makeWindow(startHour: 1, startMinute: 6, endHour: 3, endMinute: 0))
        clock.settingsChanged()
        let changedDeadline = try XCTUnwrap(clock.nextDeadline)
        XCTAssertGreaterThan(changedDeadline, originalDeadline)
        XCTAssertEqual(receiptCount, 2)

        savedSettings = savedSettings.updatingReports {
            $0.typedLatitude = 40.71
            $0.typedLongitude = -74.0
        }
        clock.settingsChanged()
        XCTAssertEqual(clock.nextDeadline, changedDeadline)
        XCTAssertEqual(receiptCount, 2, "unrelated preference saves leave the schedule alone")
        clock.stop()
    }

    func testIdleClockDoesNotTakeLibraryOrInstallOwnership() throws {
        let directory = wiltedTemporaryDirectory("background-clock-idle-ownership")
        try WiltedBackgroundOwner.prepareDirectory(directory)
        let now = try localDate(hour: 1, minute: 0, second: 0)
        let window = try makeWindow(startHour: 1, startMinute: 10, endHour: 3, endMinute: 0)
        let settings = makeSettings(window: window)
        let timer = WiltedScheduleClockTimerFake()
        let clock = WiltedScheduleClock(
            settings: { settings }, fire: { _ in XCTFail("idle clock has no due work") },
            now: { now }, timer: timer,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter()
        )

        clock.start()
        XCTAssertEqual(timer.armedDeadline, WiltedOffPeakSchedule.nextOpening(for: window, after: now))
        let installation = try XCTUnwrap(WiltedBackgroundOwner.tryInstallationLock(in: directory))
        let library = try XCTUnwrap(WiltedBackgroundOwner.tryLibraryLock(in: directory))
        installation.release()
        library.release()
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(WiltedBackgroundOwner.activeRunName).path
        ))
        clock.stop()
    }

    func testRestartDuringStartMinuteCoalescesBothQueuedAndInFlightResume() async throws {
        let window = try makeWindow(startHour: 1, startMinute: 1, endHour: 3, endMinute: 0)
        let current = makeSettings(window: window, reportHour: 1, reportMinute: 2)
        let opening = try localDate(hour: 1, minute: 1, second: 0)
        let report = try localDate(hour: 1, minute: 2, second: 0)
        var now = opening.addingTimeInterval(5)
        let timer = WiltedScheduleClockTimerFake()
        let entered = AsyncTestGate()
        let release = AsyncTestGate()
        let finished = AsyncTestGate()
        var fired: [WiltedScheduleClock.Event] = []
        let clock = WiltedScheduleClock(
            settings: { current }, fire: { event in
                fired.append(event)
                switch event {
                case .preWindow: break
                case .offPeak:
                    entered.open()
                    await release.wait()
                case .report: finished.open()
                }
            }, now: { now }, timer: timer,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter()
        )
        clock.start()
        clock.resume(.offPeak(opening: opening))
        await entered.wait()
        clock.resume(.offPeak(opening: opening))
        XCTAssertEqual(timer.armedDeadline, report)
        now = report
        timer.fire()
        release.open()
        await finished.wait()
        XCTAssertEqual(fired, [.offPeak(opening: opening), .report(scheduled: report)])
        clock.stop()
    }

    func testReportCrossingAnOffPeakCallbackIsDeliveredAfterItReturns() async throws {
        let window = try makeWindow(startHour: 1, startMinute: 1, endHour: 3, endMinute: 0)
        let current = makeSettings(window: window, reportHour: 1, reportMinute: 2)
        var now = try localDate(hour: 1, minute: 0, second: 30)
        let timer = WiltedScheduleClockTimerFake()
        let offPeakStarted = AsyncTestGate()
        let releaseOffPeak = AsyncTestGate()
        let reportFinished = AsyncTestGate()
        var fired: [WiltedScheduleClock.Event] = []
        let clock = WiltedScheduleClock(
            settings: { current },
            fire: { event in
                fired.append(event)
                switch event {
                case .preWindow: break
                case .offPeak:
                    offPeakStarted.open()
                    await releaseOffPeak.wait()
                case .report:
                    reportFinished.open()
                }
            },
            now: { now }, timer: timer,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter()
        )

        clock.start()
        let opening = try XCTUnwrap(timer.armedDeadline)
        now = opening
        timer.fire()
        await offPeakStarted.wait()
        let reportDate = try localDate(hour: 1, minute: 2, second: 0)
        XCTAssertEqual(timer.armedDeadline, reportDate, "the next independent alarm stays armed during work")

        now = reportDate
        timer.fire()
        await Task.yield()
        XCTAssertEqual(fired, [.offPeak(opening: opening)], "delivery remains sequential while Off-peak is active")

        releaseOffPeak.open()
        await reportFinished.wait()
        XCTAssertEqual(fired, [.offPeak(opening: opening), .report(scheduled: reportDate)])
        clock.stop()
    }

    func testOffPeakRunsBeforeASimultaneousReport() async throws {
        let window = try makeWindow(startHour: 1, startMinute: 1, endHour: 3, endMinute: 0)
        let settings = makeSettings(window: window, reportHour: 1, reportMinute: 1)
        var now = try localDate(hour: 1, minute: 0, second: 30)
        let timer = WiltedScheduleClockTimerFake()
        let offPeakStarted = AsyncTestGate()
        let releaseOffPeak = AsyncTestGate()
        let reportFinished = AsyncTestGate()
        var fired: [WiltedScheduleClock.Event] = []
        var expectedOpening: Date?
        let clock = WiltedScheduleClock(
            settings: { settings },
            fire: { event in
                fired.append(event)
                if case let .offPeak(opening) = event, opening == expectedOpening {
                    offPeakStarted.open()
                    await releaseOffPeak.wait()
                } else if case .report = event {
                    reportFinished.open()
                }
            },
            now: { now }, timer: timer,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter()
        )

        clock.start()
        let opening = try XCTUnwrap(timer.armedDeadline)
        expectedOpening = opening
        now = opening
        timer.fire()
        await offPeakStarted.wait()
        XCTAssertEqual(fired.first, .offPeak(opening: opening))
        releaseOffPeak.open()
        await reportFinished.wait()
        XCTAssertEqual(fired, [.offPeak(opening: opening), .report(scheduled: opening)])
        clock.stop()
    }

    func testOnlyUnclaimedReportDelayedBeyondGraceAppearsAsMissed() throws {
        let directory = wiltedTemporaryDirectory("late-daily-report")
        let claims = WiltedBackgroundReportClaims(directory: directory)
        let history = WiltedBackgroundHistory(directory: directory)
        let scheduled = try localDate(hour: 7, minute: 0, second: 0)
        let end = scheduled.addingTimeInterval(MorningReportSchedule.missedRunWindow)
        let day = MorningReportSchedule.dayKey(scheduled, calendar: .current)
        try claims.recordMissedIfUnclaimed(scheduled: scheduled, now: end, legacyDay: nil)
        try claims.recordMissedIfUnclaimed(scheduled: scheduled, now: end.addingTimeInterval(1), legacyDay: day)
        XCTAssertTrue(try history.load().isEmpty)
        for _ in 0..<2 {
            try claims.recordMissedIfUnclaimed(scheduled: scheduled, now: end.addingTimeInterval(1), legacyDay: nil)
        }
        let rows = try history.load()
        XCTAssertEqual(rows.map(\.reason), [.missedWindow])
        XCTAssertEqual(rows.first?.startedAt, scheduled)
        XCTAssertEqual(rows.first?.kind, .report)
        XCTAssertEqual(rows.first?.outcome, .skipped)
        XCTAssertEqual(rows.first?.displayReason, "The Daily report was more than two hours late.")
        let legacy = WiltedBackgroundHistory.Event(
            kind: .schedule, startedAt: scheduled, outcome: .skipped, reason: .missedWindow
        )
        XCTAssertEqual(legacy.displayReason, "Saved time passed while Wilted was closed")
        XCTAssertNil(try claims.claimedDay())
        let next = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: scheduled))
        try claims.forceClaim(dayKey: MorningReportSchedule.dayKey(next, calendar: .current), claimedAt: next)
        try claims.recordMissedIfUnclaimed(scheduled: next, now: next.addingTimeInterval(8_000), legacyDay: nil)
        XCTAssertEqual(try history.load().count, 1)
    }

    func testSleepingPastAnArmedReportPreservesItsDateForHistory() async throws {
        let window = try makeWindow(startHour: 1, startMinute: 1, endHour: 3, endMinute: 0)
        let current = makeSettings(window: window, reportHour: 7, reportMinute: 0)
        let scheduled = try localDate(hour: 7, minute: 0, second: 0)
        var now = scheduled.addingTimeInterval(-60)
        let timer = WiltedScheduleClockTimerFake()
        let fired = AsyncTestGate()
        let workspace = NotificationCenter()
        var events: [WiltedScheduleClock.Event] = []
        let clock = WiltedScheduleClock(
            settings: { current }, fire: { event in events.append(event); fired.open() },
            now: { now }, timer: timer, notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: workspace
        )
        clock.start()
        XCTAssertEqual(timer.armedDeadline, scheduled)
        now = scheduled.addingTimeInterval(MorningReportSchedule.missedRunWindow + 60)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        await fired.wait()
        XCTAssertEqual(events, [.report(scheduled: scheduled)])
        XCTAssertFalse(MorningReportSchedule.isDue(
            now: now, time: current.reportTime, lastRunDay: nil, calendar: .current
        ))
        clock.stop()
    }

    func testStopCancelsQueuedAlarmButLetsCurrentCallbackFinish() async throws {
        let window = try makeWindow(startHour: 1, startMinute: 1, endHour: 3, endMinute: 0)
        let settings = makeSettings(window: window, reportHour: 1, reportMinute: 2)
        var now = try localDate(hour: 1, minute: 0, second: 30)
        let timer = WiltedScheduleClockTimerFake()
        let offPeakStarted = AsyncTestGate()
        let releaseOffPeak = AsyncTestGate()
        let offPeakFinished = AsyncTestGate()
        var fired: [WiltedScheduleClock.Event] = []
        let clock = WiltedScheduleClock(
            settings: { settings },
            fire: { event in
                fired.append(event)
                if case .offPeak = event {
                    offPeakStarted.open()
                    await releaseOffPeak.wait()
                    offPeakFinished.open()
                }
            },
            now: { now }, timer: timer,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter()
        )

        clock.start()
        let opening = try XCTUnwrap(timer.armedDeadline)
        now = opening
        timer.fire()
        await offPeakStarted.wait()
        now = try localDate(hour: 1, minute: 2, second: 0)
        timer.fire()
        await Task.yield()
        clock.stop()
        releaseOffPeak.open()
        await offPeakFinished.wait()
        XCTAssertEqual(fired, [.offPeak(opening: opening)])
    }

    func testClockChangeDeliversOnlyAnAlreadyArmedOpening() async throws {
        let window = try makeWindow(startHour: 1, startMinute: 2, endHour: 3, endMinute: 0)
        let settings = makeSettings(window: window)
        var now = try localDate(hour: 1, minute: 0, second: 0)
        let timer = WiltedScheduleClockTimerFake()
        let center = NotificationCenter()
        let fired = AsyncTestGate()
        var delivered: WiltedScheduleClock.Event?
        let clock = WiltedScheduleClock(
            settings: { settings }, fire: { event in delivered = event; fired.open() },
            now: { now }, timer: timer,
            notificationCenter: center, workspaceNotificationCenter: NotificationCenter()
        )

        clock.start()
        let opening = try XCTUnwrap(timer.armedDeadline)
        now = opening
        center.post(name: .NSSystemClockDidChange, object: nil)
        await fired.wait()
        XCTAssertEqual(delivered, .offPeak(opening: opening))
        clock.stop()
    }

    private func makeSettings(
        window: WiltedAutomationOffPeakWindow,
        reportHour: Int? = nil,
        reportMinute: Int? = nil
    ) -> WiltedAutomationSettings {
        WiltedAutomationSettings(
            refreshPolicy: .manual,
            downloadPolicy: .manual,
            processingPolicy: .offPeak(window),
            transcriptPolicy: .bestAvailable,
            removeAds: true
        ).updatingReports { reports in
            if let reportHour, let reportMinute {
                reports.reportEnabled = true
                reports.reportTime = WiltedAutomationLocalTime(hour: reportHour, minute: reportMinute)!
            }
        }
    }

    private func makeWindow(
        startHour: Int, startMinute: Int, endHour: Int, endMinute: Int
    ) throws -> WiltedAutomationOffPeakWindow {
        try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(WiltedAutomationLocalTime(hour: startHour, minute: startMinute)),
            end: try XCTUnwrap(WiltedAutomationLocalTime(hour: endHour, minute: endMinute))
        ))
    }

    private func localDate(hour: Int, minute: Int, second: Int) throws -> Date {
        let calendar = Calendar.current
        // Keep these ordinary-minute fixtures away from DST transition dates.
        let fixtureDay = Date(timeIntervalSince1970: 1_768_478_400)
        let today = calendar.dateComponents([.era, .year, .month, .day], from: fixtureDay)
        var components = DateComponents()
        components.calendar = calendar
        components.era = today.era
        components.year = today.year
        components.month = today.month
        components.day = today.day
        components.hour = hour
        components.minute = minute
        components.second = second
        return try XCTUnwrap(calendar.date(from: components))
    }
}

@MainActor
private final class WiltedScheduleClockTimerFake: WiltedScheduleClockTimer {
    private(set) var armedDeadline: Date?
    private var handler: (@MainActor () -> Void)?

    func arm(at deadline: Date, handler: @escaping @MainActor () -> Void) {
        armedDeadline = deadline
        self.handler = handler
    }

    func cancel() {
        armedDeadline = nil
        handler = nil
    }

    func fire() {
        guard let handler else { XCTFail("no alarm is armed"); return }
        self.handler = nil
        armedDeadline = nil
        handler()
    }
}

@MainActor
private final class AsyncTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
