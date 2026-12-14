import Foundation

/// Resolves Off-peak windows using the user's local calendar and time zone.
enum WiltedOffPeakSchedule {
    private struct WindowInterval {
        let opening: Date
        let closing: Date
    }

    /// Returns the first valid saved start strictly after `date`.
    static func nextOpening(
        for window: WiltedAutomationOffPeakWindow,
        after date: Date,
        calendar: Calendar = .current
    ) -> Date? {
        let firstDay = calendar.startOfDay(for: date)
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: firstDay),
                  let interval = interval(for: day, window: window, calendar: calendar) else { continue }
            if interval.opening > date { return interval.opening }
        }
        return nil
    }

    /// Returns the opening that owns `date` in its half-open interval, if any.
    static func currentOpening(
        for window: WiltedAutomationOffPeakWindow,
        at date: Date,
        calendar: Calendar = .current
    ) -> Date? {
        let today = calendar.startOfDay(for: date)
        for offset in [-1, 0] {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  let interval = interval(for: day, window: window, calendar: calendar),
                  interval.opening <= date, date < interval.closing else { continue }
            return interval.opening
        }
        return nil
    }

    private static func interval(
        for localDay: Date,
        window: WiltedAutomationOffPeakWindow,
        calendar: Calendar
    ) -> WindowInterval? {
        guard let opening = resolve(window.start, on: localDay, calendar: calendar) else { return nil }
        let startMinute = window.start.hour * 60 + window.start.minute
        let endMinute = window.end.hour * 60 + window.end.minute
        let crossesMidnight = endMinute < startMinute
        let closingDay: Date
        if crossesMidnight {
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: localDay) else { return nil }
            closingDay = nextDay
        } else {
            closingDay = localDay
        }
        guard let closing = resolve(window.end, on: closingDay, calendar: calendar), closing > opening else {
            return nil
        }
        return WindowInterval(opening: opening, closing: closing)
    }

    /// Uses the first repeated wall time and the first valid minute after a skipped wall time.
    private static func resolve(
        _ time: WiltedAutomationLocalTime,
        on localDay: Date,
        calendar: Calendar
    ) -> Date? {
        var components = DateComponents()
        components.hour = time.hour
        components.minute = time.minute
        components.second = 0
        components.nanosecond = 0
        let searchStart = localDay.addingTimeInterval(-1)
        guard let resolved = calendar.nextDate(
            after: searchStart,
            matching: components,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        ), calendar.isDate(resolved, inSameDayAs: localDay) else { return nil }
        return resolved
    }
}
