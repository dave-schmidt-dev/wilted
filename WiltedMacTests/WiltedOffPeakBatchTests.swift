import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedOffPeakBatchTests: XCTestCase {
    func testSignalSealsEmptyDayAndDuplicateSignalDoesNotRewriteIt() throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let now = instant(2026, 12, 13, 9, 30, calendar: calendar)
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: now, calendar: calendar
        ))
        let directory = wiltedTemporaryDirectory("off-peak-empty-batch")
        let ledger = WiltedOffPeakLedger(directory: directory)

        let pending = try XCTUnwrap(ledger.signal(
            opening: opening, window: window, now: now, calendar: calendar
        ))
        XCTAssertNil(pending.members)
        XCTAssertEqual(try ledger.current(window: window, now: now, calendar: calendar), pending)
        XCTAssertTrue(try ledger.seal(
            opening: opening, window: window, members: [], now: now, calendar: calendar
        ))

        let file = directory.appendingPathComponent("off-peak-batch.json")
        let sealedBytes = try Data(contentsOf: file)
        let duplicate = try XCTUnwrap(ledger.signal(
            opening: opening, window: window, now: now, calendar: calendar
        ))
        XCTAssertEqual(duplicate.members, [])
        XCTAssertEqual(try ledger.current(window: window, now: now, calendar: calendar), duplicate)
        XCTAssertFalse(try ledger.seal(
            opening: opening, window: window, members: [], now: now, calendar: calendar
        ))
        XCTAssertEqual(try Data(contentsOf: file), sealedBytes, "a duplicate alarm must not rewrite a sealed day")
    }

    func testSealedMembershipIsExactAndNextLocalDayCanReplacePriorDay() throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let firstNow = instant(2026, 12, 13, 9, 30, calendar: calendar)
        let firstOpening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: firstNow, calendar: calendar
        ))
        let directory = wiltedTemporaryDirectory("off-peak-membership")
        let ledger = WiltedOffPeakLedger(directory: directory)
        _ = try ledger.signal(opening: firstOpening, window: window, now: firstNow, calendar: calendar)
        let member = WiltedOffPeakBatch.Member(
            episodeID: "episode-A", requestSequence: 7, attemptCount: 2, contentHash: "sha256:fixture"
        )

        XCTAssertTrue(try ledger.seal(
            opening: firstOpening, window: window, members: [member], now: firstNow, calendar: calendar
        ))
        XCTAssertEqual(try ledger.current(window: window, now: firstNow, calendar: calendar)?.members, [member])

        let nextNow = instant(2026, 12, 14, 9, 30, calendar: calendar)
        let nextOpening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: nextNow, calendar: calendar
        ))
        let nextBatch = try XCTUnwrap(ledger.signal(
            opening: nextOpening, window: window, now: nextNow, calendar: calendar
        ))
        XCTAssertEqual(nextBatch.opening, nextOpening)
        XCTAssertNil(nextBatch.members)
    }

    func testLargeEligibleMembershipIsNotClippedAtHistoryRowLimit() throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let now = instant(2026, 12, 13, 9, 30, calendar: calendar)
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: now, calendar: calendar
        ))
        let ledger = WiltedOffPeakLedger(directory: wiltedTemporaryDirectory("off-peak-large-membership"))
        _ = try ledger.signal(opening: opening, window: window, now: now, calendar: calendar)
        let members = (0..<300).map { index in
            WiltedOffPeakBatch.Member(
                episodeID: "episode-\(index)", requestSequence: index + 1, attemptCount: 0,
                contentHash: "sha256:\(String(repeating: "a", count: 64))"
            )
        }

        XCTAssertTrue(try ledger.seal(
            opening: opening, window: window, members: members, now: now, calendar: calendar
        ))
        XCTAssertEqual(try ledger.current(window: window, now: now, calendar: calendar)?.members, members)
    }

    func testChangingStartAfterSignalCannotClaimTheSameLocalDayAgain() throws {
        let calendar = makeCalendar()
        let originalWindow = try makeWindow(start: (9, 17), end: (12, 31))
        let changedWindow = try makeWindow(start: (10, 15), end: (12, 31))
        let now = instant(2026, 12, 13, 10, 30, calendar: calendar)
        let originalOpening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: originalWindow, at: now, calendar: calendar
        ))
        let changedOpening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: changedWindow, at: now, calendar: calendar
        ))
        let ledger = WiltedOffPeakLedger(directory: wiltedTemporaryDirectory("off-peak-changed-start"))
        let original = try XCTUnwrap(ledger.signal(
            opening: originalOpening, window: originalWindow, now: now, calendar: calendar
        ))

        XCTAssertNotEqual(originalOpening, changedOpening)
        XCTAssertNil(try ledger.current(window: changedWindow, now: now, calendar: calendar))
        XCTAssertNil(try ledger.signal(
            opening: changedOpening, window: changedWindow, now: now, calendar: calendar
        ))
        XCTAssertEqual(try ledger.current(window: originalWindow, now: now, calendar: calendar), original)
    }

    func testStoredOpeningSurvivesTimezoneChangeAndAdvancesOnItsNextLocalDate() throws {
        var homeCalendar = Calendar(identifier: .gregorian)
        homeCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var travelCalendar = Calendar(identifier: .gregorian)
        travelCalendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Pacific/Kiritimati"))
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let firstNow = instant(2026, 12, 13, 10, 0, calendar: homeCalendar)
        let firstOpening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: firstNow, calendar: homeCalendar
        ))
        let ledger = WiltedOffPeakLedger(directory: wiltedTemporaryDirectory("off-peak-timezone-change"))
        let firstBatch = try XCTUnwrap(ledger.signal(
            opening: firstOpening, window: window, now: firstNow, calendar: homeCalendar
        ))

        XCTAssertEqual(try ledger.current(window: window, now: firstNow, calendar: travelCalendar), firstBatch)
        var otherDisplayCalendar = Calendar(identifier: .buddhist)
        otherDisplayCalendar.timeZone = homeCalendar.timeZone
        XCTAssertEqual(
            try ledger.current(window: window, now: firstNow, calendar: otherDisplayCalendar),
            firstBatch
        )

        let nextDateNow = instant(2026, 12, 14, 9, 30, calendar: travelCalendar)
        let nextOpening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: nextDateNow, calendar: travelCalendar
        ))
        let nextBatch = try XCTUnwrap(ledger.signal(
            opening: nextOpening, window: window, now: nextDateNow, calendar: travelCalendar
        ))
        XCTAssertNotEqual(nextBatch.opening, firstBatch.opening)
        XCTAssertNil(nextBatch.members)
    }

    func testSignalRejectsFutureAndExpiredOpenings() throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let opening = instant(2026, 12, 13, 9, 17, calendar: calendar)
        let directory = wiltedTemporaryDirectory("off-peak-stale-signal")
        let ledger = WiltedOffPeakLedger(directory: directory)

        XCTAssertNil(try ledger.signal(
            opening: opening, window: window,
            now: instant(2026, 12, 13, 9, 16, calendar: calendar), calendar: calendar
        ))
        XCTAssertNil(try ledger.signal(
            opening: opening, window: window,
            now: instant(2026, 12, 13, 12, 31, calendar: calendar), calendar: calendar
        ))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("off-peak-batch.json").path
        ))

        let readOnlyDirectory = wiltedTemporaryDirectory("off-peak-current-empty")
        let readOnlyLedger = WiltedOffPeakLedger(directory: readOnlyDirectory)
        XCTAssertNil(try readOnlyLedger.current(
            window: window, now: instant(2026, 12, 13, 9, 30, calendar: calendar), calendar: calendar
        ))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: readOnlyDirectory.path), [])
    }

    func testConcurrentLedgerInstancesSignalOnceAndSealOnce() throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let now = instant(2026, 12, 13, 9, 30, calendar: calendar)
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: now, calendar: calendar
        ))
        let directory = wiltedTemporaryDirectory("off-peak-concurrent")
        let ledgers = [WiltedOffPeakLedger(directory: directory), WiltedOffPeakLedger(directory: directory)]
        let signals = ConcurrentOutcomes()

        DispatchQueue.concurrentPerform(iterations: 32) { index in
            do {
                let batch = try ledgers[index % ledgers.count].signal(
                    opening: opening, window: window, now: now, calendar: calendar
                )
                signals.append(batch: batch, sealed: nil, error: nil)
            } catch {
                signals.append(batch: nil, sealed: nil, error: String(describing: error))
            }
        }

        XCTAssertEqual(signals.values.count, 32)
        XCTAssertTrue(signals.values.allSatisfy { $0.error == nil && $0.batch?.opening == opening && $0.batch?.members == nil })

        let seals = ConcurrentOutcomes()
        DispatchQueue.concurrentPerform(iterations: 32) { index in
            do {
                let didSeal = try ledgers[index % ledgers.count].seal(
                    opening: opening, window: window, members: [], now: now, calendar: calendar
                )
                seals.append(batch: nil, sealed: didSeal, error: nil)
            } catch {
                seals.append(batch: nil, sealed: nil, error: String(describing: error))
            }
        }

        XCTAssertEqual(seals.values.count, 32)
        XCTAssertTrue(seals.values.allSatisfy { $0.error == nil })
        XCTAssertEqual(seals.values.filter { $0.sealed == true }.count, 1)
        XCTAssertEqual(try ledgers[0].current(window: window, now: now, calendar: calendar)?.members, [])
    }

    func testCorruptLedgerThrowsAndPreservesOriginalBytes() throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let now = instant(2026, 12, 13, 9, 30, calendar: calendar)
        let directory = wiltedTemporaryDirectory("off-peak-corrupt")
        let file = directory.appendingPathComponent("off-peak-batch.json")
        let corrupt = Data("not an off-peak record".utf8)
        try WiltedBackgroundFile.write(corrupt, to: file)
        let ledger = WiltedOffPeakLedger(directory: directory)

        XCTAssertThrowsError(try ledger.current(window: window, now: now, calendar: calendar)) {
            XCTAssertEqual($0 as? WiltedOffPeakLedger.LedgerError, .invalidRecord)
        }
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: now, calendar: calendar
        ))
        XCTAssertThrowsError(try ledger.signal(
            opening: opening, window: window, now: now, calendar: calendar
        ))
        XCTAssertEqual(try Data(contentsOf: file), corrupt)
    }

    func testRealAlarmSavesDamagedBytesSkipsOnlyTodayAndCanRunTomorrow() async throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let opening = instant(2026, 12, 13, 9, 17, calendar: calendar)
        let tomorrow = instant(2026, 12, 14, 9, 17, calendar: calendar)
        for damaged in [Data("bad record".utf8), Data(repeating: 7, count: 4 * 1024 * 1024 + 1)] {
            let directory = wiltedTemporaryDirectory("off-peak-damaged-alarm")
            let ledger = WiltedOffPeakLedger(directory: directory)
            let file = directory.appendingPathComponent("off-peak-batch.json")
            try WiltedBackgroundFile.write(damaged, to: file)
            for afterQuit in [true, false] {
                let skipped = try await ledger.signalAtAlarm(
                    opening: opening, window: window, now: opening, afterQuit: afterQuit, calendar: calendar
                )
                XCTAssertEqual(skipped?.members, [])
            }
            let backups = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ).filter { $0.lastPathComponent.hasPrefix("off-peak-batch-damaged-") }
            XCTAssertEqual(backups.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), damaged)
            let history = try WiltedBackgroundHistory(directory: directory).load()
            XCTAssertEqual(history.map(\.reason), [.scheduleRecovered])
            XCTAssertEqual(history.first?.outcome, .skipped)
            XCTAssertTrue(history.first?.afterQuit == true)
            let next = try await ledger.signalAtAlarm(
                opening: tomorrow, window: window, now: tomorrow, afterQuit: false, calendar: calendar
            )
            XCTAssertEqual(next?.opening, tomorrow)
            XCTAssertNil(next?.members)
        }
    }

    func testAlarmLeavesUnrecognizedFileAloneAndReportsThatItSkipped() async throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let opening = instant(2026, 12, 13, 9, 17, calendar: calendar)
        let directory = wiltedTemporaryDirectory("off-peak-invalid-path")
        let ledger = WiltedOffPeakLedger(directory: directory)
        let folder = directory.appendingPathComponent("off-peak-batch.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("unrelated")
        let original = Data("original".utf8)
        try original.write(to: file)
        do {
            _ = try await ledger.signalAtAlarm(
                opening: opening, window: window, now: opening, afterQuit: false, calendar: calendar
            )
            XCTFail("An unexpected path must never be treated as a damaged record")
        } catch WiltedOffPeakLedger.LedgerError.unsafeFile {}
        XCTAssertEqual(try Data(contentsOf: file), original)
        let events = try WiltedBackgroundHistory(directory: directory).load()
        XCTAssertEqual(events.map(\.reason), [.scheduleUnavailable])
        XCTAssertEqual(events.first?.afterQuit, false)
    }

    func testAlarmWaitsForBriefLedgerContentionWithoutBlockingTheMainActor() async throws {
        let calendar = makeCalendar()
        let window = try makeWindow(start: (9, 17), end: (12, 31))
        let opening = instant(2026, 12, 13, 9, 17, calendar: calendar)
        let directory = wiltedTemporaryDirectory("off-peak-alarm-contention")
        let ledger = WiltedOffPeakLedger(directory: directory)
        guard case let .acquired(lock) = try WiltedBackgroundFileLock.acquire(
            directory: directory, name: "off-peak-batch.lock", nonblocking: true
        ) else { return XCTFail("fixture must hold the ledger lock") }
        let pending = Task { @MainActor in
            try await ledger.signalAtAlarm(
                opening: opening, window: window, now: opening, afterQuit: false, calendar: calendar
            )
        }
        try await Task.sleep(for: .milliseconds(350))
        lock.release()
        let batch = try await pending.value
        XCTAssertEqual(batch?.opening, opening)
        XCTAssertNil(batch?.members)
        XCTAssertTrue(try WiltedBackgroundHistory(directory: directory).load().isEmpty)
    }

    private func makeCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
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

private struct ConcurrentOutcome: Sendable {
    let batch: WiltedOffPeakBatch?
    let sealed: Bool?
    let error: String?
}

private final class ConcurrentOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [ConcurrentOutcome] = []

    var values: [ConcurrentOutcome] {
        lock.lock()
        defer { lock.unlock() }
        return storedValues
    }

    func append(batch: WiltedOffPeakBatch?, sealed: Bool?, error: String?) {
        lock.lock()
        storedValues.append(ConcurrentOutcome(batch: batch, sealed: sealed, error: error))
        lock.unlock()
    }
}
