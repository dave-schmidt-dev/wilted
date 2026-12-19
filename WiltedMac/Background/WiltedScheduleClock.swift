import AppKit
import Dispatch
import Foundation

@MainActor
protocol WiltedScheduleClockTimer: AnyObject {
    var armedDeadline: Date? { get }
    func arm(at deadline: Date, handler: @escaping @MainActor () -> Void)
    func cancel()
}

@MainActor
private final class WiltedWallScheduleTimer: WiltedScheduleClockTimer {
    private var source: DispatchSourceTimer?
    private var generation = 0
    private(set) var armedDeadline: Date?

    func arm(at deadline: Date, handler: @escaping @MainActor () -> Void) {
        cancel()
        generation &+= 1
        let generation = self.generation
        let source = DispatchSource.makeTimerSource(queue: .main)
        self.source = source
        armedDeadline = deadline
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.source = nil
                self.armedDeadline = nil
                handler()
            }
        }
        let delay = max(0, deadline.timeIntervalSinceNow)
        let milliseconds = Int(min(delay * 1_000, Double(Int.max)))
        source.schedule(
            wallDeadline: DispatchWallTime.now() + .milliseconds(milliseconds),
            repeating: .never,
            leeway: .seconds(2)
        )
        source.resume()
    }

    func cancel() {
        generation &+= 1
        source?.setEventHandler {}
        source?.cancel()
        source = nil
        armedDeadline = nil
    }
}

/// One wall-clock alarm for the nearest saved Off-peak opening or report time.
/// It never polls: changes and wake notifications invalidate and recompute it.
@MainActor
final class WiltedScheduleClock {
    enum Event: Hashable, Sendable {
        /// The readiness check, due `preWindowLead` before an Off-peak opening.
        case preWindow(opening: Date)
        case offPeak(opening: Date)
        case report(scheduled: Date)
    }

    /// How long before an Off-peak opening the readiness check runs.
    static let preWindowLead: TimeInterval = 30 * 60

    static let settingsChangedNotification = Notification.Name("com.zerodelta.wilted.schedule-settings-changed")
    static let reportGrace: TimeInterval = MorningReportSchedule.missedRunWindow

    private let settings: @MainActor () -> WiltedAutomationSettings
    private let fire: @MainActor (Event) async -> Void
    private let now: @MainActor () -> Date
    private let timer: any WiltedScheduleClockTimer
    private let notificationCenter: NotificationCenter
    private let workspaceNotificationCenter: NotificationCenter
    private let deadlineDidChange: @MainActor (Date?, UInt64) -> Void
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var distributedSettingsObserver: NSObjectProtocol?
    private var deliveryTask: Task<Void, Never>?
    private var started = false
    private var generation: UInt64 = 0
    private var revision: UInt64 = 0
    private var lastScheduledSettings: ScheduleSettings?
    private var pendingEvents: [Event] = []
    private var currentEvent: Event?
    private var armedOffPeakOpening: Date?
    private var armedReportDate: Date?
    /// A second alarm, so the pre-window check never moves `nextDeadline`.
    /// Nil disables the check, which keeps older callers unchanged.
    private let preWindowTimer: (any WiltedScheduleClockTimer)?
    private var armedPreWindow: (opening: Date, fireAt: Date)?
    private var lastPreWindowOpening: Date?

    private(set) var nextDeadline: Date?
    private(set) var nextEventDescription: String?

    init(
        settings: @escaping @MainActor () -> WiltedAutomationSettings,
        fire: @escaping @MainActor (Event) async -> Void,
        deadlineDidChange: @escaping @MainActor (Date?, UInt64) -> Void = { _, _ in }
    ) {
        self.settings = settings
        self.fire = fire
        self.now = { Date() }
        self.timer = WiltedWallScheduleTimer()
        self.preWindowTimer = WiltedWallScheduleTimer()
        self.notificationCenter = .default
        self.workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
        self.deadlineDidChange = deadlineDidChange
    }

    /// Deterministic timer seam. Production uses the two-argument initializer.
    init(
        settings: @escaping @MainActor () -> WiltedAutomationSettings,
        fire: @escaping @MainActor (Event) async -> Void,
        now: @escaping @MainActor () -> Date,
        timer: any WiltedScheduleClockTimer,
        notificationCenter: NotificationCenter = .default,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        deadlineDidChange: @escaping @MainActor (Date?, UInt64) -> Void = { _, _ in },
        preWindowTimer: (any WiltedScheduleClockTimer)? = nil
    ) {
        self.settings = settings
        self.fire = fire
        self.now = now
        self.timer = timer
        self.preWindowTimer = preWindowTimer
        self.notificationCenter = notificationCenter
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.deadlineDidChange = deadlineDidChange
    }

    /// Starts the clock and checks only a report in its existing grace window
    /// or an Off-peak alarm whose opening minute is now.
    func start() {
        guard !started else { return }
        started = true
        observeInvalidations()
        lastScheduledSettings = ScheduleSettings(settings())
        let current = now()
        let events = startupEvents(at: current)
        if events.isEmpty {
            rearm(after: current)
        } else {
            deliver(events)
        }
    }

    /// Stops only the waiting timer. A callback already in progress finishes.
    func stop() {
        guard started else { return }
        started = false
        generation &+= 1
        timer.cancel()
        cancelPreWindow()
        armedOffPeakOpening = nil
        armedReportDate = nil
        pendingEvents.removeAll()
        publishDeadline(nil, event: nil)
        removeObservers()
    }

    /// Saved settings changes establish a future alarm; they never backfill.
    func settingsChanged() {
        guard started else { return }
        let current = ScheduleSettings(settings())
        guard current != lastScheduledSettings else { return }
        lastScheduledSettings = current
        generation &+= 1
        timer.cancel()
        armedOffPeakOpening = nil
        armedReportDate = nil
        rearm(after: now())
    }

    /// Posts an invalidation only. The settings writer must persist first.
    static func notifySettingsChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            settingsChangedNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func observeInvalidations() {
        let localNames: [Notification.Name] = [
            .NSSystemClockDidChange,
            .NSSystemTimeZoneDidChange
        ]
        for name in localNames {
            let token = notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.environmentChanged(name) }
            }
            observers.append((notificationCenter, token))
        }
        let wakeToken = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.wokeFromSleep() }
        }
        observers.append((workspaceNotificationCenter, wakeToken))
        distributedSettingsObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.settingsChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.settingsChanged() }
        }
    }

    private func removeObservers() {
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
        if let distributedSettingsObserver {
            DistributedNotificationCenter.default().removeObserver(distributedSettingsObserver)
            self.distributedSettingsObserver = nil
        }
    }

    private func environmentChanged(_: Notification.Name) {
        guard started else { return }
        let date = now()
        // Preserve only an alarm that was already armed. A zone change must
        // not invent an Off-peak opening; report due checks keep their own
        // grace window and follow the current local clock.
        var events = armedEventsDue(at: date)
        events.append(contentsOf: startupReportIfDue(at: date))
        if let armedPreWindow, date >= armedPreWindow.fireAt, date < armedPreWindow.opening {
            events.append(.preWindow(opening: armedPreWindow.opening))
        }
        invalidateArmedTimer()
        if events.isEmpty { rearm(after: date) }
        else { deliver(ordered(events)) }
    }

    private func wokeFromSleep() {
        guard started else { return }
        let date = now()
        // A check missed during sleep still runs while the opening is ahead.
        let events = armedEventsDue(at: date) + startupReportIfDue(at: date) + preWindowIfDue(at: date)
        invalidateArmedTimer()
        if events.isEmpty { rearm(after: date) }
        else { deliver(ordered(events)) }
    }

    private func startupEvents(at date: Date) -> [Event] {
        var events = startupReportIfDue(at: date)
        if case let .offPeak(window) = settings().processingPolicy,
           let opening = WiltedOffPeakSchedule.currentOpening(for: window, at: date),
           date >= opening, date < opening.addingTimeInterval(60) {
            events.append(.offPeak(opening: opening))
        }
        events.append(contentsOf: preWindowIfDue(at: date))
        return ordered(events)
    }

    /// The readiness check for the next opening, once its lead has begun and
    /// before the opening itself. Each opening is delivered at most once.
    private func preWindowIfDue(at date: Date) -> [Event] {
        guard preWindowTimer != nil, case let .offPeak(window) = settings().processingPolicy,
              let opening = WiltedOffPeakSchedule.nextOpening(for: window, after: date),
              date >= opening.addingTimeInterval(-Self.preWindowLead),
              lastPreWindowOpening != opening else { return [] }
        return [.preWindow(opening: opening)]
    }

    private func cancelPreWindow() {
        preWindowTimer?.cancel()
        armedPreWindow = nil
    }

    /// Arms only a future lead time. Wake and launch deliver a missed one.
    private func rearmPreWindow(after date: Date) {
        cancelPreWindow()
        guard let preWindowTimer, case let .offPeak(window) = settings().processingPolicy,
              let opening = WiltedOffPeakSchedule.nextOpening(for: window, after: date),
              lastPreWindowOpening != opening else { return }
        let fireAt = opening.addingTimeInterval(-Self.preWindowLead)
        guard fireAt > date else { return }
        armedPreWindow = (opening, fireAt)
        let scheduledGeneration = generation
        preWindowTimer.arm(at: fireAt) { [weak self] in
            guard let self, self.started, self.generation == scheduledGeneration else { return }
            self.preWindowTimerDelivered()
        }
    }

    private func preWindowTimerDelivered() {
        guard let armed = armedPreWindow, now() >= armed.fireAt else { return }
        armedPreWindow = nil
        lastPreWindowOpening = armed.opening
        enqueue([.preWindow(opening: armed.opening)])
    }

    private func startupReportIfDue(at date: Date) -> [Event] {
        let current = settings()
        guard current.reportEnabled,
              let scheduled = MorningReportSchedule.scheduledDate(
                on: date, at: current.reportTime, calendar: .current
              ), date >= scheduled,
              date.timeIntervalSince(scheduled) <= Self.reportGrace else { return [] }
        return [.report(scheduled: scheduled)]
    }

    private func armedEventsDue(at date: Date) -> [Event] {
        var events: [Event] = []
        let current = settings()
        // An actual alarm that expired during sleep still needs its history
        // decision. Each owner separately checks the grace before building.
        if current.reportEnabled, let armedReportDate, date >= armedReportDate {
            events.append(.report(scheduled: armedReportDate))
        }
        if case let .offPeak(window) = current.processingPolicy,
           let armedOffPeakOpening,
           let actualOpening = WiltedOffPeakSchedule.currentOpening(for: window, at: date),
           actualOpening == armedOffPeakOpening,
           date >= armedOffPeakOpening {
            events.append(.offPeak(opening: armedOffPeakOpening))
        }
        return ordered(events)
    }

    private func rearm(after date: Date) {
        guard started else { return }
        rearmPreWindow(after: date)
        let current = settings()
        armedOffPeakOpening = nil
        armedReportDate = nil
        var candidates: [(Date, Event)] = []
        if current.reportEnabled,
           let reportDate = nextReportDate(after: date, time: current.reportTime) {
            armedReportDate = reportDate
            candidates.append((reportDate, .report(scheduled: reportDate)))
        }
        if case let .offPeak(window) = current.processingPolicy,
           let opening = WiltedOffPeakSchedule.nextOpening(for: window, after: date) {
            armedOffPeakOpening = opening
            candidates.append((opening, .offPeak(opening: opening)))
        }
        guard let earliest = candidates.map(\.0).min() else {
            if nextDeadline != nil || nextEventDescription != nil { publishDeadline(nil, event: nil) }
            return
        }
        let simultaneous = ordered(candidates.filter { $0.0 == earliest }.map(\.1))
        let description = simultaneous.map(eventKey).joined(separator: "+")
        nextDeadline = earliest
        nextEventDescription = description
        revision &+= 1
        deadlineDidChange(earliest, revision)
        let scheduledGeneration = generation
        timer.arm(at: earliest) { [weak self] in
            guard let self, self.started, self.generation == scheduledGeneration else { return }
            self.timerDelivered(generation: scheduledGeneration)
        }
    }

    private func timerDelivered(generation scheduledGeneration: UInt64) {
        guard started, generation == scheduledGeneration else { return }
        let events = armedEventsDue(at: now())
        timer.cancel()
        if events.isEmpty {
            armedOffPeakOpening = nil
            armedReportDate = nil
            rearm(after: now())
        } else {
            generation &+= 1
            armedOffPeakOpening = nil
            armedReportDate = nil
            deliver(ordered(events))
        }
    }

    private func deliver(_ events: [Event]) {
        guard started else { return }
        for case let .preWindow(opening) in events { lastPreWindowOpening = opening }
        timer.cancel()
        // Arm the next independent deadline before starting any work. When
        // callbacks finish, leave a concurrent timer delivery undisturbed.
        rearm(after: now())
        enqueue(events)
    }

    /// A persisted alarm or a released owner may resume through the same
    /// serial delivery path. Neither can move the next wall-clock alarm.
    func resume(_ event: Event) {
        guard started else { return }
        enqueue([event])
    }

    private func enqueue(_ events: [Event]) {
        for event in ordered(events) where event != currentEvent && !pendingEvents.contains(event) {
            pendingEvents.append(event)
        }
        guard deliveryTask == nil, !pendingEvents.isEmpty else { return }
        deliveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !self.pendingEvents.isEmpty {
                guard self.started else { break }
                let event = self.pendingEvents.removeFirst()
                self.currentEvent = event
                await self.fire(event)
                self.currentEvent = nil
            }
            self.pendingEvents.removeAll()
            self.deliveryTask = nil
        }
    }

    private func nextReportDate(after date: Date, time: WiltedAutomationLocalTime) -> Date? {
        var components = DateComponents()
        components.hour = time.hour
        components.minute = time.minute
        components.second = 0
        return Calendar.current.nextDate(
            after: date,
            matching: components,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        )
    }

    private func eventKey(_ event: Event) -> String {
        switch event {
        case .preWindow: "preWindow"
        case .offPeak: "offPeak"
        case .report: "report"
        }
    }

    private func ordered(_ events: [Event]) -> [Event] {
        var seen: Set<Event> = []
        let uniqueEvents = events.filter { seen.insert($0).inserted }
        // The check precedes its opening; the report follows both.
        func rank(_ event: Event) -> Int {
            switch event {
            case .preWindow: 0
            case .offPeak: 1
            case .report: 2
            }
        }
        return uniqueEvents.sorted { rank($0) < rank($1) }
    }

    private func publishDeadline(_ deadline: Date?, event: String?) {
        nextDeadline = deadline
        nextEventDescription = event
        revision &+= 1
        deadlineDidChange(deadline, revision)
    }

    private func invalidateArmedTimer() {
        generation &+= 1
        timer.cancel()
        cancelPreWindow()
        armedOffPeakOpening = nil
        armedReportDate = nil
    }

    private struct ScheduleSettings: Equatable {
        let processing: WiltedAutomationProcessingPolicy
        let reportEnabled: Bool
        let reportTime: WiltedAutomationLocalTime

        init(_ settings: WiltedAutomationSettings) {
            processing = settings.processingPolicy
            reportEnabled = settings.reportEnabled
            reportTime = settings.reportTime
        }
    }
}
