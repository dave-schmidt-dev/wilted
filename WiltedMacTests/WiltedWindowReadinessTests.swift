import AppKit
import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedWindowReadinessTests: XCTestCase {
    private typealias Readiness = WiltedWindowReadiness
    private let allLocalIDs = ["helper", "speech-service", "models", "worker", "ffmpeg", "labeller"]
    private let opening = Date(timeIntervalSince1970: 1_800_000_000)

    func testEachFailingCheckProducesItsFailedResultWithReasonAndFix() async throws {
        for failing in allLocalIDs {
            let probes = fakeProbes(CheckCounter(), overrides: [
                failing: .failed("\(failing) is broken", fix: "repair \(failing)")
            ])
            let result = await Readiness().run(
                Readiness.checks(for: .local, probes: probes), binding: makeBinding(mode: .local)
            )

            XCTAssertEqual(result.checks.map(\.id), allLocalIDs, "results keep the check order")
            XCTAssertEqual(result.status, .failed)
            for check in result.checks {
                if check.id == failing {
                    XCTAssertEqual(check.status, .failed)
                    XCTAssertEqual(check.reason, "\(failing) is broken")
                    XCTAssertEqual(check.fix, "repair \(failing)")
                } else {
                    XCTAssertEqual(check.status, .ready, "\(check.id) is unaffected by \(failing)")
                }
            }
            XCTAssertTrue(result.summary.contains("1 failed"))
            XCTAssertTrue(result.summary.contains("\(failing) is broken"))
        }
    }

    func testWarningKeepsItsReasonAndFix() async throws {
        let warned = await Readiness().run(
            Readiness.checks(for: .local, probes: fakeProbes(CheckCounter(), overrides: [
                "helper": .warning("not confirmed", fix: "open Wilted once")
            ])),
            binding: makeBinding(mode: .local)
        )
        XCTAssertEqual(warned.status, .warning)
        XCTAssertEqual(warned.checks.first?.fix, "open Wilted once")
    }

    func testCheckListIsChosenByMode() {
        let probes = fakeProbes(CheckCounter())
        let cloudOnly = Readiness.Check(id: "cloud-job", title: "Cloud job") { .ready() }

        XCTAssertEqual(
            Readiness.checks(for: .local, probes: probes, cloud: [cloudOnly]).map(\.id),
            allLocalIDs, "Local never takes Cloud checks"
        )
        XCTAssertEqual(
            Readiness.checks(for: .cloud, probes: probes, cloud: [cloudOnly]).map(\.id),
            ["helper", "worker", "ffmpeg", "labeller", "cloud-job"],
            "Cloud skips the local speech service and models"
        )
    }

    func testHungCheckTimesOutAtTwentySecondsWithoutBlockingTheOthers() async throws {
        XCTAssertEqual(Readiness().checkTimeout, .seconds(20))
        XCTAssertEqual(Readiness().totalTimeout, .seconds(90))
        let requested = Log<Duration>()
        let gate = ReleaseGate()
        defer { gate.release() }
        // The fake sleep keeps the real 20 s limit visible but lets the test finish fast.
        let engine = Readiness(sleep: { duration in
            requested.add(duration)
            try await Task.sleep(for: .milliseconds(50))
        })
        let hung = Readiness.Check(id: "hung", title: "Hung check") { await gate.wait(); return .ready() }
        let quick = Readiness.Check(id: "quick", title: "Quick check") { .ready() }

        let started = Date()
        let result = await engine.run([quick, hung, quick], binding: makeBinding(mode: .local))

        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "a hung check never holds the run")
        XCTAssertEqual(result.checks.map(\.status), [.ready, .failed, .ready])
        XCTAssertEqual(result.checks[1].reason, "Hung check did not answer within 20 seconds.")
        XCTAssertNotNil(result.checks[1].fix)
        XCTAssertEqual(Set(requested.values), [.seconds(20)])
    }

    func testProgressReportsEachCheckAsItStartsAndFinishes() async throws {
        let updates = Log<Readiness.Progress>()
        _ = await Readiness().run(
            Readiness.checks(for: .local, probes: fakeProbes(CheckCounter())),
            binding: makeBinding(mode: .local), progress: { updates.add($0) }
        )

        let all = updates.values
        XCTAssertEqual(all.first, .init(total: 6, completed: 0, running: []))
        XCTAssertEqual(all.last, .init(total: 6, completed: 6, running: []))
        XCTAssertEqual(all.map(\.completed), all.map(\.completed).sorted(), "progress never moves backwards")
    }

    func testEngineProgressCarriesMonotoneSequenceNumbers() async throws {
        let updates = Log<Readiness.Progress>()
        _ = await Readiness().run(
            Readiness.checks(for: .local, probes: fakeProbes(CheckCounter())),
            binding: makeBinding(mode: .local), progress: { updates.add($0) }
        )

        let sequences = updates.values.map(\.sequence)
        XCTAssertEqual(sequences.first, 0, "the initial report carries sequence zero")
        XCTAssertEqual(sequences, sequences.sorted(), "sequences are monotone")
        XCTAssertEqual(Set(sequences).count, sequences.count, "no two updates share a sequence number")
    }

    func testProgressApplyKeepsTheNewestUpdateWhenEqualCountsArriveOutOfOrder() {
        let progress = WiltedWindowReadinessProgress()
        progress.begin(total: 2)
        progress.apply(.init(total: 2, completed: 0, running: ["Second", "First"], sequence: 2))
        progress.apply(.init(total: 2, completed: 0, running: ["First"], sequence: 1))

        XCTAssertEqual(
            progress.runningTitles, ["Second", "First"],
            "an older update with the same completed count never rolls the running list back"
        )

        progress.apply(.init(total: 2, completed: 1, running: [], sequence: 3))
        XCTAssertEqual(progress.completed, 1)
        progress.apply(.init(total: 2, completed: 0, running: ["First"], sequence: 2))
        XCTAssertEqual(progress.completed, 1, "a stale update never moves completed backwards")
        progress.apply(.init(total: 2, completed: 0, running: ["First"], sequence: 4))
        XCTAssertEqual(progress.completed, 1, "a newer update still cannot reduce the completed count")
    }

    func testACheckNeverGetsMoreThanTheTotalBudget() async throws {
        let requested = Log<Duration>()
        let stableClock = LateClock(
            base: Date(timeIntervalSince1970: 1_800_000_000), offset: 0
        )
        let engine = Readiness(
            checkTimeout: .seconds(100), totalTimeout: .seconds(90),
            sleep: { duration in
                requested.add(duration)
                try await Task.sleep(for: .milliseconds(20))
            },
            clock: { stableClock.read() }
        )
        let hung = Readiness.Check(id: "hung", title: "Hung check") {
            try? await Task.sleep(for: .seconds(30))
            return .ready()
        }

        _ = await engine.run([hung], binding: makeBinding(mode: .local))

        XCTAssertEqual(requested.values, [.seconds(90)], "the run's 90 s total caps each check")
    }

    func testALateProbeKeepsTheFractionalBudgetLeftFromTheSharedRunStart() async throws {
        let requested = Log<Duration>()
        let lateClock = LateClock(
            base: Date(timeIntervalSince1970: 1_800_000_000), offset: 80.5
        )
        let engine = Readiness(
            sleep: { duration in
                requested.add(duration)
                try await Task.sleep(for: .milliseconds(20))
            },
            clock: { lateClock.read() }
        )
        let hung = Readiness.Check(id: "hung", title: "Hung check") {
            try? await Task.sleep(for: .seconds(30))
            return .ready()
        }

        let result = await engine.run([hung], binding: makeBinding(mode: .local))

        XCTAssertEqual(
            requested.values, [.seconds(9.5)],
            "a probe starting 80.5 s into the run keeps only the fractional budget left"
        )
        XCTAssertEqual(result.startedAt, lateClock.base, "the run's start is the shared clock reading")
    }

    func testAProbeStartingPastTheTotalBudgetFailsWithoutStartingIt() async throws {
        let requested = Log<Duration>()
        let started = Log<String>()
        let lateClock = LateClock(
            base: Date(timeIntervalSince1970: 1_800_000_000), offset: 120
        )
        let engine = Readiness(
            sleep: { duration in
                requested.add(duration)
                try await Task.sleep(for: .milliseconds(20))
            },
            clock: { lateClock.read() }
        )
        let expired = Readiness.Check(id: "expired", title: "Expired check") {
            started.add("ran")
            return .ready()
        }

        let result = await engine.run([expired], binding: makeBinding(mode: .local))

        XCTAssertTrue(requested.values.isEmpty, "an expired probe starts no timer")
        XCTAssertTrue(started.values.isEmpty, "an expired check cannot win a zero-duration race")
        XCTAssertEqual(result.checks.first?.status, .failed)
        XCTAssertEqual(result.checks.first?.reason, "Expired check did not answer within 0 seconds.")
    }

    func testStoredResultMatchesOnlyItsOpeningModeAndConfiguration() async throws {
        let store = WiltedWindowReadinessStore(directory: wiltedTemporaryDirectory("readiness-store"))
        let binding = makeBinding(mode: .local)
        let result = await Readiness().run(
            Readiness.checks(for: .local, probes: fakeProbes(CheckCounter())), binding: binding
        )
        try await store.save(result)

        let same = try await store.matching(binding)
        XCTAssertEqual(same, result)
        for other in [
            makeBinding(mode: .cloud), makeBinding(mode: .local, digest: "changed"),
            makeBinding(mode: .local, opening: opening.addingTimeInterval(86_400)),
        ] {
            let found = try await store.matching(other)
            XCTAssertNil(found)
        }
    }

    func testDigestChangesWithTheSettingsThatDecideReadiness() {
        let base = makeSettings(window: nil)
        let digest = Readiness.configDigest(mode: .local, settings: base)

        XCTAssertEqual(digest, Readiness.configDigest(mode: .local, settings: base))
        XCTAssertNotEqual(digest, Readiness.configDigest(mode: .cloud, settings: base))
        XCTAssertNotEqual(digest, Readiness.configDigest(
            mode: .local, settings: base.settingTranscriptionModel(.cohere2BQ4)
        ))
        XCTAssertNotEqual(digest, Readiness.configDigest(mode: .local, settings: base, labeller: "codexCLI"))
    }

    func testDigestBindsTheAfterQuitPreferenceBecauseItChangesTheHelperCheck() {
        let base = makeSettings(window: nil)
        let off = Readiness.configDigest(mode: .local, settings: base, afterQuitEnabled: false)

        XCTAssertEqual(off, Readiness.configDigest(mode: .local, settings: base))
        XCTAssertNotEqual(
            off,
            Readiness.configDigest(mode: .local, settings: base, afterQuitEnabled: true),
            "flipping the after-Quit preference must invalidate a stored result"
        )
    }

    func testOpeningReusesAMatchingResultAndAttachesItToTheWindowRecord() async throws {
        let directory = wiltedTemporaryDirectory("readiness-reuse")
        let counter = CheckCounter()
        let coordinator = makeCoordinator(directory: directory, counter: counter)
        let settings = makeSettings(window: nil)

        let earlyRun = await coordinator.runBeforeWindow(opening: opening, settings: settings, now: opening)
        let early = try XCTUnwrap(earlyRun)
        XCTAssertEqual(counter.total, 6)

        let used = try await ensureResult(coordinator, settings)
        XCTAssertEqual(used, early)
        XCTAssertEqual(counter.total, 6, "a matching stored result is reused, not rerun")
        let record = try XCTUnwrap(try WiltedWindowLedger(directory: directory).current(opening: opening))
        XCTAssertEqual(record.readinessSummary, early.summary)
        XCTAssertEqual(record.transcriptionMode, .local)
    }

    func testMissingResultAtOpeningRunsTheChecksAndStaleOpeningIsNotAttached() async throws {
        let directory = wiltedTemporaryDirectory("readiness-missing")
        let counter = CheckCounter()
        let coordinator = makeCoordinator(directory: directory, counter: counter)
        let settings = makeSettings(window: nil)

        let result = try await ensureResult(coordinator, settings)
        XCTAssertEqual(counter.total, 6)
        XCTAssertEqual(
            try WiltedWindowLedger(directory: directory).current(opening: opening)?.readinessSummary, result.summary
        )

        let later = opening.addingTimeInterval(86_400)
        _ = await ensure(coordinator, settings, opening: later, current: false)
        XCTAssertNil(try WiltedWindowLedger(directory: directory).current(opening: later),
                     "an opening that is no longer current gets no record")
    }

    func testCloudOpeningRerunsReadinessInsteadOfReusingAStoredLocalResult() async throws {
        let directory = wiltedTemporaryDirectory("readiness-cloud")
        let counter = CheckCounter()
        let modes = Log<Readiness.Mode>()
        let coordinator = makeCoordinator(
            directory: directory, counter: counter, mode: { modes.values.last ?? .local }
        )
        let settings = makeSettings(window: nil)

        _ = await coordinator.runBeforeWindow(opening: opening, settings: settings, now: opening)
        XCTAssertEqual(counter.count("speech-service"), 1)

        modes.add(.cloud)
        let cloud = try await ensureResult(coordinator, settings)

        XCTAssertEqual(cloud.binding.mode, .cloud)
        XCTAssertEqual(cloud.checks.map(\.id), ["helper", "worker", "ffmpeg", "labeller"])
        XCTAssertEqual(counter.count("helper"), 2, "the stored Local result was not reused")
        XCTAssertEqual(counter.count("speech-service"), 1, "Cloud never runs the local speech check")
        let record = try XCTUnwrap(try WiltedWindowLedger(directory: directory).current(opening: opening))
        XCTAssertEqual(record.transcriptionMode, .cloud)
    }

    func testCancelledRunStoresNothing() async throws {
        let directory = wiltedTemporaryDirectory("readiness-cancel")
        let gate = ReleaseGate()
        let started = ReleaseGate()
        defer { gate.release() }
        let coordinator = WiltedWindowReadinessCoordinator(directory: directory) { _, _ in
            [Readiness.Check(id: "hung", title: "Hung") {
                started.release()
                await gate.wait()
                return .ready()
            }]
        }
        let settings = makeSettings(window: nil)
        let run = Task { @MainActor in
            await coordinator.runBeforeWindow(opening: self.opening, settings: settings, now: self.opening)
        }
        await started.wait()
        XCTAssertEqual(coordinator.progress.statusText, "Checking readiness: 0 of 1 done")

        coordinator.cancelAll()
        let result = await run.value

        XCTAssertNil(result)
        XCTAssertNil(coordinator.progress.statusText)
        let stored = try await WiltedWindowReadinessStore(directory: directory)
            .matching(coordinator.binding(opening: opening, settings: settings))
        XCTAssertNil(stored)
    }

    func testClockSchedulesTheCheckThirtyMinutesBeforeOpeningAndLeavesTheOpeningAlarmAlone() async throws {
        let settings = makeSettings(window: try makeWindow(startHour: 3, endHour: 5))
        var now = try localDate(hour: 1, minute: 0)
        let openingDate = try localDate(hour: 3, minute: 0)
        let timers = (main: ReadinessTimerFake(), pre: ReadinessTimerFake())
        var fired: [WiltedScheduleClock.Event] = []
        let clock = WiltedScheduleClock(
            settings: { settings }, fire: { fired.append($0) }, now: { now }, timer: timers.main,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter(),
            preWindowTimer: timers.pre
        )

        clock.start()

        XCTAssertEqual(timers.pre.armedDeadline, try localDate(hour: 2, minute: 30))
        XCTAssertEqual(timers.main.armedDeadline, openingDate)
        XCTAssertEqual(clock.nextDeadline, openingDate, "the receipt deadline stays the opening")
        XCTAssertEqual(clock.nextEventDescription, "offPeak")
        now = try localDate(hour: 2, minute: 30)
        timers.pre.fire()
        try await waitUntil { fired.count == 1 }
        XCTAssertEqual(fired, [.preWindow(opening: openingDate)])
        XCTAssertNil(timers.pre.armedDeadline, "the check fires once per opening")
        clock.stop()
    }

    func testWakeDeliversAMissedCheckOnceWhileTheOpeningIsAhead() async throws {
        let settings = makeSettings(window: try makeWindow(startHour: 3, endHour: 5))
        var now = try localDate(hour: 1, minute: 0)
        let workspace = NotificationCenter()
        var fired: [WiltedScheduleClock.Event] = []
        let clock = WiltedScheduleClock(
            settings: { settings }, fire: { fired.append($0) }, now: { now },
            timer: ReadinessTimerFake(), notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: workspace, preWindowTimer: ReadinessTimerFake()
        )
        clock.start()

        now = try localDate(hour: 2, minute: 45)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { fired.count == 1 }
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(fired, [.preWindow(opening: try localDate(hour: 3, minute: 0))])
        clock.stop()
    }

    func testMissedCheckIsRerunWhenTheOpeningArrives() async throws {
        let directory = wiltedTemporaryDirectory("readiness-missed")
        let counter = CheckCounter()
        let coordinator = makeCoordinator(directory: directory, counter: counter)
        let settings = makeSettings(window: try makeWindow(startHour: 3, endHour: 5))
        var now = try localDate(hour: 1, minute: 0)
        let openingDate = try localDate(hour: 3, minute: 0)
        let timers = (main: ReadinessTimerFake(), pre: ReadinessTimerFake())
        var delivered: [WiltedScheduleClock.Event] = []
        let clock = WiltedScheduleClock(
            settings: { settings },
            fire: { event in
                delivered.append(event)
                switch event {
                case let .preWindow(opening):
                    _ = await coordinator.runBeforeWindow(opening: opening, settings: settings, now: now)
                case let .offPeak(opening):
                    _ = await coordinator.ensureForOpening(
                        opening: opening, settings: settings, now: now, isStillCurrent: { true }
                    )
                case .report:
                    break
                }
            },
            now: { now }, timer: timers.main,
            notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter(),
            preWindowTimer: timers.pre
        )
        clock.start()

        // The Mac was asleep through the lead time, so the pre-window alarm never ran.
        now = openingDate.addingTimeInterval(5)
        timers.main.fire()
        try await waitUntil {
            try WiltedWindowLedger(directory: directory).current(opening: openingDate)?.readinessSummary != nil
        }

        XCTAssertEqual(counter.total, 6, "the missed check ran once, at the opening")
        XCTAssertEqual(delivered, [.offPeak(opening: openingDate)])
        let stored = try await WiltedWindowReadinessStore(directory: directory)
            .matching(coordinator.binding(opening: openingDate, settings: settings))
        XCTAssertNotNil(stored, "the rerun result is stored for the opening")
        XCTAssertEqual(timers.pre.armedDeadline, try localDate(hour: 2, minute: 30).addingTimeInterval(86_400),
                       "the next opening gets its own check")
        clock.stop()
    }

    func testControllerRunsTheCheckBeforeTheWindowAndReusesItAtOpening() async throws {
        let opening = try dateToday(hour: 12, minute: 0)
        var now = try dateToday(hour: 11, minute: 0)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("readiness-controller"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(makeSettings(window: try makeWindow(startHour: 12, endHour: 13)))
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let directory = model.libraryURL.deletingLastPathComponent()
        let counter = CheckCounter()
        let coordinator = makeCoordinator(directory: directory, counter: counter)
        let timers = (main: ReadinessTimerFake(), pre: ReadinessTimerFake())
        let controller = WiltedMacScheduleController(
            model: model, now: { now }, readiness: coordinator
        ) { settings, fire in
            WiltedScheduleClock(
                settings: settings, fire: fire, now: { now }, timer: timers.main,
                notificationCenter: NotificationCenter(), workspaceNotificationCenter: NotificationCenter(),
                preWindowTimer: timers.pre
            )
        }
        model.installDailyScheduleControllerForTesting(controller)
        controller.start()
        XCTAssertEqual(timers.pre.armedDeadline, opening.addingTimeInterval(-1_800))

        now = opening.addingTimeInterval(-1_800)
        timers.pre.fire()
        try await waitUntil { counter.total == 6 }
        XCTAssertNil(try WiltedWindowLedger(directory: directory).current(opening: opening),
                     "the early check does not create a window record")

        now = opening.addingTimeInterval(20)
        timers.main.fire()
        try await waitUntil {
            try WiltedWindowLedger(directory: directory).current(opening: opening)?.readinessSummary != nil
        }
        XCTAssertEqual(counter.total, 6, "the matching early result is used, not rerun")
    }

    private func ensure(
        _ coordinator: WiltedWindowReadinessCoordinator, _ settings: WiltedAutomationSettings,
        opening: Date? = nil, current: Bool = true
    ) async -> Readiness.Result? {
        let date = opening ?? self.opening
        return await coordinator.ensureForOpening(
            opening: date, settings: settings, now: date, isStillCurrent: { current }
        )
    }

    private func ensureResult(
        _ coordinator: WiltedWindowReadinessCoordinator, _ settings: WiltedAutomationSettings
    ) async throws -> Readiness.Result {
        let result = await ensure(coordinator, settings)
        return try XCTUnwrap(result)
    }

    private func makeBinding(
        mode: Readiness.Mode, digest: String = "digest", opening: Date? = nil
    ) -> Readiness.Binding {
        .init(opening: opening ?? self.opening, mode: mode, configDigest: digest)
    }

    private func makeCoordinator(
        directory: URL, counter: CheckCounter, mode: @escaping @MainActor () -> Readiness.Mode = { .local }
    ) -> WiltedWindowReadinessCoordinator {
        let probes = fakeProbes(counter)
        return WiltedWindowReadinessCoordinator(
            directory: directory,
            makeChecks: { mode, _ in Readiness.checks(for: mode, probes: probes) },
            mode: { _ in mode() }
        )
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

    private func localDate(hour: Int, minute: Int) throws -> Date {
        // Keep these ordinary-minute fixtures away from DST transition dates.
        let day = Date(timeIntervalSince1970: 1_768_478_400)
        return try XCTUnwrap(Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day))
    }

    private func dateToday(hour: Int, minute: Int) throws -> Date {
        let today = Calendar.current.startOfDay(for: Date())
        return try XCTUnwrap(Calendar.current.date(byAdding: .minute, value: hour * 60 + minute, to: today))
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

private func fakeProbes(
    _ counter: CheckCounter, overrides: [String: WiltedWindowReadiness.Outcome] = [:]
) -> WiltedWindowReadiness.Probes {
    func probe(_ id: String) -> @Sendable () async -> WiltedWindowReadiness.Outcome {
        { counter.hit(id); return overrides[id] ?? .ready() }
    }
    return .init(
        helper: probe("helper"), speechService: probe("speech-service"), models: probe("models"),
        worker: probe("worker"), ffmpeg: probe("ffmpeg"), labeller: probe("labeller")
    )
}

private typealias CheckCounter = Log<String>

private extension Log where Value == String {
    func hit(_ id: String) { add(id) }
    func count(_ id: String) -> Int { values.filter { $0 == id }.count }
    var total: Int { values.count }
}

private final class Log<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []

    func add(_ value: Value) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// A check that stays suspended until the test releases it. One waiter only.
private final class ReleaseGate: @unchecked Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func wait() async { for await _ in stream {} }
    func release() { continuation.finish() }
}

/// A clock whose every call after the first is `offset` seconds later than
/// the base, so a test can place a probe late in a run deterministically.
private final class LateClock: @unchecked Sendable {
    let base: Date
    private let offset: TimeInterval
    private let lock = NSLock()
    private var calls = 0

    init(base: Date, offset: TimeInterval) {
        self.base = base
        self.offset = offset
    }

    func read() -> Date {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        return calls == 1 ? base : base.addingTimeInterval(offset)
    }
}

@MainActor
private final class ReadinessTimerFake: WiltedScheduleClockTimer {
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
