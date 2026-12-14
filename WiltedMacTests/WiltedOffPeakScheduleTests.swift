import Foundation
import XCTest
@testable import WiltedMac

final class WiltedOffPeakScheduleTests: XCTestCase {
    func testNextOpeningUsesSavedMinuteAndIsStrictlyFuture() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let window = try makeWindow(start: (5, 17), end: (7, 41))
        let before = instant(2026, 12, 13, 5, 16, calendar: calendar)
        let opening = instant(2026, 12, 13, 5, 17, calendar: calendar)

        XCTAssertEqual(WiltedOffPeakSchedule.nextOpening(for: window, after: before, calendar: calendar), opening)
        XCTAssertEqual(
            WiltedOffPeakSchedule.nextOpening(for: window, after: opening, calendar: calendar),
            instant(2026, 12, 14, 5, 17, calendar: calendar)
        )
    }

    func testCurrentOpeningUsesHalfOpenCrossMidnightWindow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let window = try makeWindow(start: (22, 15), end: (1, 35))
        let opening = instant(2026, 12, 13, 22, 15, calendar: calendar)

        XCTAssertEqual(
            WiltedOffPeakSchedule.currentOpening(
                for: window, at: instant(2026, 12, 14, 0, 20, calendar: calendar), calendar: calendar
            ),
            opening
        )
        XCTAssertEqual(
            WiltedOffPeakSchedule.currentOpening(for: window, at: opening, calendar: calendar), opening
        )
        XCTAssertNil(WiltedOffPeakSchedule.currentOpening(
            for: window, at: instant(2026, 12, 14, 1, 35, calendar: calendar), calendar: calendar
        ))
    }

    func testSpringGapMovesToFirstValidMinuteWhenStillInsideWindow() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let window = try makeWindow(start: (2, 30), end: (3, 15))
        let adjustedOpening = instant(2026, 3, 8, 3, 0, calendar: calendar)

        XCTAssertEqual(
            WiltedOffPeakSchedule.nextOpening(
                for: window, after: instant(2026, 3, 8, 1, 59, calendar: calendar), calendar: calendar
            ),
            adjustedOpening
        )
        XCTAssertEqual(
            WiltedOffPeakSchedule.currentOpening(
                for: window, at: instant(2026, 3, 8, 3, 5, calendar: calendar), calendar: calendar
            ),
            adjustedOpening
        )
        XCTAssertNil(WiltedOffPeakSchedule.currentOpening(
            for: window, at: instant(2026, 3, 8, 3, 15, calendar: calendar), calendar: calendar
        ))
    }

    func testFallOverlapUsesFirstOccurrenceAndDoesNotRearmForSecond() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let window = try makeWindow(start: (1, 30), end: (2, 15))
        let dayStart = instant(2026, 11, 1, 0, 0, calendar: calendar)
        var matching = DateComponents()
        matching.hour = 1
        matching.minute = 30
        matching.second = 0
        let firstOccurrence = try XCTUnwrap(calendar.nextDate(
            after: dayStart,
            matching: matching,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        ))
        let secondOccurrence = try XCTUnwrap(calendar.nextDate(
            after: firstOccurrence,
            matching: matching,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .last,
            direction: .forward
        ))

        XCTAssertEqual(
            WiltedOffPeakSchedule.nextOpening(for: window, after: dayStart, calendar: calendar),
            firstOccurrence
        )
        XCTAssertEqual(
            WiltedOffPeakSchedule.currentOpening(for: window, at: secondOccurrence, calendar: calendar),
            firstOccurrence
        )
        XCTAssertEqual(
            WiltedOffPeakSchedule.nextOpening(for: window, after: firstOccurrence, calendar: calendar),
            instant(2026, 11, 2, 1, 30, calendar: calendar)
        )
    }

    private func makeWindow(
        start: (Int, Int),
        end: (Int, Int)
    ) throws -> WiltedAutomationOffPeakWindow {
        let startTime = try XCTUnwrap(WiltedAutomationLocalTime(hour: start.0, minute: start.1))
        let endTime = try XCTUnwrap(WiltedAutomationLocalTime(hour: end.0, minute: end.1))
        return try XCTUnwrap(WiltedAutomationOffPeakWindow(start: startTime, end: endTime))
    }

    private func instant(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int,
                         calendar: Calendar) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        return calendar.date(from: components)!
    }
}
