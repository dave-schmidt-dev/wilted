import Foundation
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedWindowLedgerRecoveryTests: XCTestCase {
    private struct Fixture {
        let calendar: Calendar
        let window: WiltedAutomationOffPeakWindow
        let opening: Date
        let now: Date
        let directory: URL
    }

    func testFreshWriterRecoversMissingAdmissionAndClosesAfterLastMember() async throws {
        let fixture = try makeFixture("window-recovery-missing-admission")
        let members = [member("episode-a", sequence: 1), member("episode-b", sequence: 2)]
        try seal(members, in: fixture)

        let windowLedger = WiltedWindowLedger(directory: fixture.directory)
        XCTAssertNil(try windowLedger.current(opening: fixture.opening))

        await report("episode-a", title: "First", in: fixture)
        var record = try XCTUnwrap(try windowLedger.current(opening: fixture.opening))
        XCTAssertEqual(record.expectedMembers, ["episode-a", "episode-b"])
        XCTAssertNil(record.closedAt)
        XCTAssertEqual(record.episodes.map(\.itemID), ["episode-a"])

        await report("episode-b", title: "Second", in: fixture)
        record = try XCTUnwrap(try windowLedger.current(opening: fixture.opening))
        XCTAssertEqual(record.expectedMembers, ["episode-a", "episode-b"])
        XCTAssertEqual(record.episodes.map(\.itemID), ["episode-a", "episode-b"])
        XCTAssertNotNil(record.closedAt)
    }

    func testCloseIfCompleteCreatesRecordFromSealedBatchWhenAdmissionWasMissing() async throws {
        let fixture = try makeFixture("window-recovery-close-creates-record")
        try seal([member("episode-a", sequence: 1)], in: fixture)

        await WiltedOffPeakWindowWriters.closeIfComplete(
            directory: fixture.directory, opening: fixture.opening, at: fixture.now
        )

        let record = try XCTUnwrap(
            try WiltedWindowLedger(directory: fixture.directory).current(opening: fixture.opening)
        )
        XCTAssertEqual(record.expectedMembers, ["episode-a"])
        XCTAssertTrue(record.episodes.isEmpty)
        XCTAssertNil(record.closedAt)
    }

    func testRecoveryPreservesReadinessAndEarlierEpisodeOrder() async throws {
        let fixture = try makeFixture("window-recovery-preserves-record")
        try seal([
            member("episode-a", sequence: 1), member("episode-b", sequence: 2)
        ], in: fixture)
        let ledger = WiltedWindowLedger(directory: fixture.directory)
        _ = try ledger.open(
            opening: fixture.opening, now: fixture.now, readinessSummary: "Speech model ready"
        )
        _ = try ledger.recordEpisode(
            opening: fixture.opening,
            episode: .init(itemID: "episode-a", title: "Existing result", outcome: .prepared),
            now: fixture.now
        )

        await WiltedOffPeakWindowWriters.closeIfComplete(
            directory: fixture.directory, opening: fixture.opening, at: fixture.now
        )
        await report("episode-b", title: "Later result", in: fixture)

        let record = try XCTUnwrap(try ledger.current(opening: fixture.opening))
        XCTAssertEqual(record.readinessSummary, "Speech model ready")
        XCTAssertEqual(record.expectedMembers, ["episode-a", "episode-b"])
        XCTAssertEqual(record.episodes.map(\.itemID), ["episode-a", "episode-b"])
        XCTAssertEqual(record.episodes.first?.title, "Existing result")
        XCTAssertNotNil(record.closedAt)
    }

    func testDifferentOrUnsealedBatchNeverSuppliesMembership() async throws {
        let fixture = try makeFixture("window-recovery-opening-mismatch")
        let batchLedger = WiltedOffPeakLedger(directory: fixture.directory)
        _ = try XCTUnwrap(try batchLedger.signal(
            opening: fixture.opening, window: fixture.window,
            now: fixture.now, calendar: fixture.calendar
        ))

        await report("episode-a", title: "Unsealed result", in: fixture)
        let windowLedger = WiltedWindowLedger(directory: fixture.directory)
        let unsealed = try XCTUnwrap(try windowLedger.current(opening: fixture.opening))
        XCTAssertNil(unsealed.expectedMembers)
        XCTAssertNil(unsealed.closedAt)

        let otherOpening = fixture.opening.addingTimeInterval(24 * 60 * 60)
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: fixture.directory, opening: otherOpening, itemID: "episode-b",
            title: "Different opening", startedAt: nil, finishedAt: fixture.now.addingTimeInterval(24 * 60 * 60),
            outcome: .prepared
        )
        let different = try XCTUnwrap(try windowLedger.current(opening: otherOpening))
        XCTAssertNil(different.expectedMembers)
        XCTAssertEqual(different.episodes.map(\.itemID), ["episode-b"])
        XCTAssertNil(try windowLedger.current(opening: fixture.opening)?.expectedMembers)
    }

    func testMalformedBatchDoesNotDiscardReportedEpisode() async throws {
        let fixture = try makeFixture("window-recovery-malformed-batch")
        try WiltedBackgroundFile.write(
            Data("malformed batch".utf8),
            to: fixture.directory.appendingPathComponent("off-peak-batch.json")
        )

        await report("episode-a", title: "Reported result", in: fixture)

        let record = try XCTUnwrap(
            try WiltedWindowLedger(directory: fixture.directory).current(opening: fixture.opening)
        )
        XCTAssertNil(record.expectedMembers)
        XCTAssertEqual(record.episodes.map(\.itemID), ["episode-a"])
        XCTAssertEqual(record.episodes.first?.title, "Reported result")
    }

    func testDuplicateEpisodeIDsWithDifferentSequencesDeduplicateForWindowMembership() async throws {
        let fixture = try makeFixture("window-recovery-duplicate-id")
        try seal([
            member("episode-a", sequence: 1), member("episode-a", sequence: 2)
        ], in: fixture)

        await report("episode-a", title: "Prepared once", in: fixture)

        let record = try XCTUnwrap(
            try WiltedWindowLedger(directory: fixture.directory).current(opening: fixture.opening)
        )
        XCTAssertEqual(record.expectedMembers, ["episode-a"])
        XCTAssertEqual(record.episodes.map(\.itemID), ["episode-a"])
        XCTAssertNotNil(record.closedAt)
    }

    func testWindowEndUsesFirstRepeatedFallBackTimeAndRejectsScheduleMismatch() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let window = try makeWindow(start: (0, 30), end: (1, 30))
        let opening = instant(2026, 11, 1, 0, 30, calendar: calendar)

        let end = try XCTUnwrap(WiltedOffPeakWindowWriters.windowEnd(
            opening: opening, window: window, calendar: calendar
        ))
        XCTAssertEqual(end.timeIntervalSince(opening), 60 * 60, accuracy: 1)
        XCTAssertEqual(calendar.timeZone.secondsFromGMT(for: end), -4 * 60 * 60)
        XCTAssertEqual(
            WiltedOffPeakSchedule.currentOpening(
                for: window, at: end.addingTimeInterval(-1), calendar: calendar
            ), opening
        )
        XCTAssertNil(WiltedOffPeakSchedule.currentOpening(for: window, at: end, calendar: calendar))

        let mismatched = try makeWindow(start: (0, 31), end: (1, 30))
        XCTAssertNil(WiltedOffPeakWindowWriters.windowEnd(
            opening: opening, window: mismatched, calendar: calendar
        ))
    }

    private func makeFixture(_ name: String) throws -> Fixture {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date()
        let start = try localTime(now.addingTimeInterval(-60 * 60), calendar: calendar)
        let end = try localTime(now.addingTimeInterval(3 * 60 * 60), calendar: calendar)
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(start: start, end: end))
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: now, calendar: calendar
        ))
        return Fixture(
            calendar: calendar, window: window, opening: opening, now: now,
            directory: wiltedTemporaryDirectory(name)
        )
    }

    private func makeWindow(start: (Int, Int), end: (Int, Int)) throws -> WiltedAutomationOffPeakWindow {
        try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(WiltedAutomationLocalTime(hour: start.0, minute: start.1)),
            end: try XCTUnwrap(WiltedAutomationLocalTime(hour: end.0, minute: end.1))
        ))
    }

    private func localTime(_ date: Date, calendar: Calendar) throws -> WiltedAutomationLocalTime {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return try XCTUnwrap(WiltedAutomationLocalTime(
            hour: try XCTUnwrap(parts.hour), minute: try XCTUnwrap(parts.minute)
        ))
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

    private func member(_ id: String, sequence: Int) -> WiltedOffPeakBatch.Member {
        WiltedOffPeakBatch.Member(
            episodeID: id, requestSequence: sequence, attemptCount: 0,
            contentHash: "sha256:\(id)-\(sequence)"
        )
    }

    private func seal(_ members: [WiltedOffPeakBatch.Member], in fixture: Fixture) throws {
        let ledger = WiltedOffPeakLedger(directory: fixture.directory)
        _ = try ledger.signal(
            opening: fixture.opening, window: fixture.window,
            now: fixture.now, calendar: fixture.calendar
        )
        XCTAssertTrue(try ledger.seal(
            opening: fixture.opening, window: fixture.window, members: members,
            now: fixture.now, calendar: fixture.calendar
        ))
    }

    private func report(_ id: String, title: String, in fixture: Fixture) async {
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: fixture.directory, opening: fixture.opening, itemID: id,
            title: title, startedAt: nil, finishedAt: fixture.now, outcome: .prepared
        )
    }
}
