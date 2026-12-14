import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedMacDailyScheduleTests: XCTestCase {
    func testOpeningAlarmWaitsForBootstrapAndSealsTheEmptyDay() async throws {
        let opening = try dateToday(hour: 0, minute: 0)
        let now = opening.addingTimeInterval(30)
        let window = try offPeakWindow(start: 0, end: 60)
        let gate = ScheduleBootstrapGate()
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("daily-opening-bootstrap"),
            storeBootstrap: { url in
                await gate.holdUntilReleased()
                return try LocalLibraryStore(url: url)
            },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(settings(window: window))

        let timer = ManualWiltedScheduleTimer()
        let controller = makeController(model: model, now: { now }, timer: timer)
        model.installDailyScheduleControllerForTesting(controller)
        model.startDailyScheduleClock()
        model.startStoreBootstrap()

        for _ in 0..<200 {
            if await gate.hasEntered { break }
            await Task.yield()
        }
        for _ in 0..<200 {
            if controller.pendingOpeningForTesting != nil { break }
            await Task.yield()
        }
        let openingHeldDuringBootstrap = controller.pendingOpeningForTesting
        await gate.release()
        await model.waitForStoreBootstrap()

        XCTAssertEqual(openingHeldDuringBootstrap, opening,
                       "the actual alarm is retained while library startup is in progress")
        let ledger = WiltedOffPeakLedger(directory: model.libraryURL.deletingLastPathComponent())
        let batch = try XCTUnwrap(try ledger.current(window: window, now: now))
        XCTAssertEqual(batch.opening, opening)
        XCTAssertEqual(batch.members, [], "an empty opening is sealed and cannot admit late arrivals")
    }

    func testReportAlarmIsIndependentAndOffPeakAlarmSurvivesHiding() async throws {
        let reportTime = try XCTUnwrap(WiltedAutomationLocalTime(hour: 7, minute: 0))
        let opening = try dateToday(hour: 12, minute: 0)
        var now = try dateToday(hour: 6, minute: 59)
        let window = try offPeakWindow(start: 12 * 60, end: 13 * 60)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("daily-report-and-opening"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        let scheduledSettings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: .offPeak(window), transcriptPolicy: .bestAvailable, removeAds: true
        ).updatingReports {
            $0.reportEnabled = true
            $0.reportTime = reportTime
        }
        model.setAutomationSettings(scheduledSettings)
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()

        let timer = ManualWiltedScheduleTimer()
        var reportDeliveries: [Date] = []
        let controller = makeController(
            model: model, now: { now }, timer: timer,
            reportRunner: { reportDeliveries.append($0) }
        )
        model.installDailyScheduleControllerForTesting(controller)
        controller.start()
        XCTAssertEqual(timer.armedDeadline, try dateToday(hour: 7, minute: 0))

        now = try dateToday(hour: 7, minute: 0)
        timer.fire()
        try await waitUntil { reportDeliveries.count == 1 }
        XCTAssertEqual(reportDeliveries, [now], "the report gets its own scheduled delivery")

        let ledger = WiltedOffPeakLedger(directory: model.libraryURL.deletingLastPathComponent())
        XCTAssertNil(try ledger.current(window: window, now: now),
                     "a report alarm cannot create an Off-peak queue decision")
        XCTAssertEqual(timer.armedDeadline, opening)

        model.checkpointForBackground()
        XCTAssertEqual(timer.armedDeadline, opening, "hiding stops feed refresh but leaves the daily alarm armed")
        now = opening.addingTimeInterval(20)
        timer.fire()
        try await waitUntil { try ledger.current(window: window, now: now)?.members != nil }
        let batch = try XCTUnwrap(try ledger.current(window: window, now: now))
        XCTAssertEqual(batch.members, [])
    }

    func testHiddenOpeningStartsOnlyItsSavedEligibleTicketAndLeavesLateDownloadPending() async throws {
        let initialNow = Date()
        let opening = try nextHourOpening(after: initialNow.addingTimeInterval(2 * 60 * 60))
        var now = initialNow
        let window = try offPeakWindow(start: minuteOfDay(opening), end: minuteOfDay(
            Calendar.current.date(byAdding: .hour, value: 1, to: opening)!
        ))
        let directory = wiltedTemporaryDirectory("daily-hidden-eligible-ticket")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/daily-hidden.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let enclosureA = try XCTUnwrap(URL(string: "https://media.example.test/daily-hidden-a.mp3"))
        let episodeA = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "daily-hidden-a", enclosureURL: enclosureA
        )
        let originalWindow = try offPeakWindow(
            start: minuteOfDay(opening.addingTimeInterval(1_800)),
            end: minuteOfDay(opening.addingTimeInterval(3_600))
        )
        let created = Timestamp(initialNow)
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Daily hidden fixture", createdAt: created
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
            episodeA, guid: "daily-hidden-a", feedID: feedID, feedURL: feedURL,
            enclosureURL: enclosureA, publishedAt: initialNow, directory: directory,
            store: store, created: created
        )

        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory, storeBootstrap: { _ in store },
            podcastPipelineRunnerFactory: { CancellingPodcastPipelineRunner() },
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(settings(window: originalWindow))
        model.startStoreBootstrap()
        await model.waitForStoreBootstrap()
        let episode = try XCTUnwrap(model.episodes.first { $0.id == episodeA.rawValue })
        let sequence = model.registerPreparationRequest(for: episodeA.rawValue)
        var ticketA: WorkTicket?
        for _ in 0..<200 {
            ticketA = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeA.rawValue)
            if ticketA?.requestSequence == sequence { break }
            await Task.yield()
        }
        XCTAssertEqual(ticketA?.state, .pending, "the eligible request is durably pending before Start")
        model.admitAutomaticPreparation(for: episode, at: initialNow)
        XCTAssertTrue(model.isDeferredForOffPeak(episodeA.rawValue))
        // The admitted options stay fixed, but the alarm follows a later Settings edit.
        model.setAutomationSettings(settings(window: window))

        let timer = ManualWiltedScheduleTimer()
        let controller = makeController(model: model, now: { now }, timer: timer)
        model.installDailyScheduleControllerForTesting(controller)
        controller.start()
        XCTAssertEqual(timer.armedDeadline, opening)
        model.checkpointForBackground()
        XCTAssertEqual(timer.armedDeadline, opening, "hiding the window keeps the one-shot alarm armed")

        now = opening.addingTimeInterval(20)
        timer.fire()
        let ledger = WiltedOffPeakLedger(directory: model.libraryURL.deletingLastPathComponent())
        var batch: WiltedOffPeakBatch?
        var attemptedTicket: WorkTicket?
        for _ in 0..<300 {
            batch = try ledger.current(window: window, now: now)
            attemptedTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeA.rawValue)
            if batch?.members?.contains(where: { $0.episodeID == episodeA.rawValue }) == true,
               (attemptedTicket?.attemptCount ?? 0) > 0 { break }
            await Task.yield()
        }
        let savedBatch = try XCTUnwrap(batch)
        XCTAssertEqual(savedBatch.members?.map(\.episodeID), [episodeA.rawValue])
        XCTAssertEqual(attemptedTicket?.attemptCount, 1,
                       "the hidden GUI advances an eligible ticket through the injected opening alarm")

        let lateCompletion = opening.addingTimeInterval(30)
        let enclosureB = try XCTUnwrap(URL(string: "https://media.example.test/daily-hidden-b.mp3"))
        let episodeB = try ItemID.derivePodcastEpisode(
            feedURL: feedURL, rssGUID: "daily-hidden-b", enclosureURL: enclosureB
        )
        try await WiltedMacModelTests.addDownloadedUnpreparedEpisode(
            episodeB, guid: "daily-hidden-b", feedID: feedID, feedURL: feedURL,
            enclosureURL: enclosureB, publishedAt: lateCompletion, directory: directory,
            store: store, created: Timestamp(lateCompletion)
        )
        await model.reloadLibraryRows()
        let lateEpisode = try XCTUnwrap(model.episodes.first { $0.id == episodeB.rawValue })
        let lateSequence = model.registerPreparationRequest(for: episodeB.rawValue)
        var lateTicket: WorkTicket?
        for _ in 0..<200 {
            lateTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeB.rawValue)
            if lateTicket?.requestSequence == lateSequence { break }
            await Task.yield()
        }
        XCTAssertEqual(lateTicket?.state, .pending)
        model.admitAutomaticPreparation(for: lateEpisode, at: lateCompletion)
        XCTAssertTrue(model.isDeferredForOffPeak(episodeB.rawValue))
        XCTAssertNil(model.podcastPreparationTasks[episodeB.rawValue],
                     "a download completed after Start is deferred without being dispatched")

        let unchangedBatch = try XCTUnwrap(try ledger.current(window: window, now: now))
        XCTAssertEqual(unchangedBatch.members?.map(\.episodeID), [episodeA.rawValue],
                       "a later arrival cannot expand the sealed opening")
        let finalLateTicket = try await store.workTicket(kind: .podcastPreparation, subjectID: episodeB.rawValue)
        XCTAssertEqual(finalLateTicket?.state, .pending)
        XCTAssertEqual(finalLateTicket?.attemptCount, 0)
    }

    func testSettingsEditRearmsOnlyAtTheNextSavedOpening() throws {
        let now = try dateToday(hour: 12, minute: 0)
        let original = try offPeakWindow(start: 13 * 60, end: 14 * 60)
        let edited = try offPeakWindow(start: 11 * 60, end: 12 * 60 + 30)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("daily-edit-rearm"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(settings(window: original))

        let timer = ManualWiltedScheduleTimer()
        let controller = makeController(model: model, now: { now }, timer: timer)
        model.installDailyScheduleControllerForTesting(controller)
        model.startDailyScheduleClock()
        XCTAssertEqual(timer.armedDeadline, try dateToday(hour: 13, minute: 0))

        model.setAutomationSettings(settings(window: edited))
        let tomorrow = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: 1, to: now))
        let nextOpening = try XCTUnwrap(Calendar.current.date(
            bySettingHour: 11, minute: 0, second: 0, of: tomorrow
        ))
        XCTAssertEqual(timer.armedDeadline, nextOpening,
                       "editing to a window already in progress does not invent an earlier opening")
    }

    func testCancelledQuitStopsThenRearmsTheDailyAlarm() async throws {
        let now = try dateToday(hour: 10, minute: 0)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("daily-cancelled-quit"),
            preferences: WiltedMacTestPreferences.ephemeral()
        )
        addTeardownBlock { await model.close() }
        model.setAutomationSettings(settings(window: try offPeakWindow(start: 11 * 60, end: 12 * 60)))
        let timer = ManualWiltedScheduleTimer()
        let controller = makeController(model: model, now: { now }, timer: timer)
        model.installDailyScheduleControllerForTesting(controller)
        model.startDailyScheduleClock()
        let opening = try dateToday(hour: 11, minute: 0)
        XCTAssertEqual(timer.armedDeadline, opening)

        model.stopAdmittingWorkForTermination()
        XCTAssertNil(timer.armedDeadline, "the quit path stops waiting alarms")
        model.resumeAdmittingWorkAfterCancelledTermination()
        XCTAssertEqual(timer.armedDeadline, opening, "a cancelled quit restores the saved alarm")
    }

    private func makeController(
        model: WiltedMacModel,
        now: @escaping @MainActor () -> Date,
        timer: ManualWiltedScheduleTimer,
        reportRunner: WiltedMacScheduleController.ScheduledReportRunner? = nil
    ) -> WiltedMacScheduleController {
        WiltedMacScheduleController(model: model, now: now, scheduledReportRunner: reportRunner) { settings, fire in
            WiltedScheduleClock(
                settings: settings, fire: fire, now: now, timer: timer,
                notificationCenter: NotificationCenter(),
                workspaceNotificationCenter: NotificationCenter()
            )
        }
    }

    private func settings(window: WiltedAutomationOffPeakWindow) -> WiltedAutomationSettings {
        WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: .offPeak(window), transcriptPolicy: .bestAvailable, removeAds: true
        )
    }

    private func offPeakWindow(start: Int, end: Int) throws -> WiltedAutomationOffPeakWindow {
        let startTime = try XCTUnwrap(WiltedAutomationLocalTime(hour: start / 60, minute: start % 60))
        let endTime = try XCTUnwrap(WiltedAutomationLocalTime(hour: end / 60, minute: end % 60))
        return try XCTUnwrap(WiltedAutomationOffPeakWindow(start: startTime, end: endTime))
    }

    private func dateToday(hour: Int, minute: Int) throws -> Date {
        let today = Calendar.current.startOfDay(for: Date())
        return try XCTUnwrap(Calendar.current.date(byAdding: .minute, value: hour * 60 + minute, to: today))
    }

    private func nextHourOpening(after date: Date) throws -> Date {
        let interval = try XCTUnwrap(Calendar.current.dateInterval(of: .hour, for: date))
        return interval.start
    }

    private func minuteOfDay(_ date: Date) -> Int {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    private func waitUntil(
        _ predicate: @MainActor () throws -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0..<200 {
            if try predicate() { return }
            await Task.yield()
        }
        XCTAssertTrue(try predicate(), file: file, line: line)
    }
}

@MainActor
private final class ManualWiltedScheduleTimer: WiltedScheduleClockTimer {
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

    func fire() { handler?() }
}

private actor ScheduleBootstrapGate {
    private(set) var hasEntered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func holdUntilReleased() async {
        hasEntered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
