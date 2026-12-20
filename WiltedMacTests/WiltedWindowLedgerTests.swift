import Foundation
import XCTest
import WiltedDomain
import WiltedProducer
@testable import WiltedMac

@MainActor
final class WiltedWindowLedgerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testOpeningWithPreparedFailedAndSkippedEpisodesYieldsOneClosedRecord() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-three")
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = base

        let opened = try ledger.open(
            opening: opening, now: opening, transcriptionMode: .local,
            readinessSummary: "Speech ready; model ready"
        )
        XCTAssertEqual(opened.opening, opening)
        XCTAssertNil(opened.closedAt)
        XCTAssertEqual(opened.transcriptionMode, .local)
        XCTAssertEqual(opened.readinessSummary, "Speech ready; model ready")

        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-prepared", title: "Prepared episode",
                startedAt: opening.addingTimeInterval(10), finishedAt: opening.addingTimeInterval(40),
                outcome: .prepared, transcriptionSeconds: 22, estimatedUSD: nil
            ),
            now: opening.addingTimeInterval(40)
        )
        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-failed", title: "Failed episode",
                startedAt: opening.addingTimeInterval(45), finishedAt: opening.addingTimeInterval(55),
                outcome: .failed, failureReason: "workerTimedOut", transcriptionSeconds: 5
            ),
            now: opening.addingTimeInterval(55)
        )
        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-skipped", title: "Skipped episode",
                startedAt: nil, finishedAt: opening.addingTimeInterval(60),
                outcome: .skipped, failureReason: "held"
            ),
            now: opening.addingTimeInterval(60)
        )
        let closedAt = opening.addingTimeInterval(90)
        let closed = try ledger.close(opening: opening, at: closedAt)

        XCTAssertEqual(closed.closedAt, closedAt)
        let records = try ledger.load()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.opening, opening)
        XCTAssertEqual(record.closedAt, closedAt)
        XCTAssertEqual(record.transcriptionMode, .local)
        XCTAssertEqual(record.readinessSummary, "Speech ready; model ready")
        XCTAssertEqual(record.episodes.count, 3)
        XCTAssertEqual(Set(record.episodes.map(\.outcome)), [.prepared, .failed, .skipped])
        let prepared = try XCTUnwrap(record.episodes.first { $0.itemID == "item-prepared" })
        XCTAssertEqual(prepared.title, "Prepared episode")
        XCTAssertEqual(prepared.startedAt, opening.addingTimeInterval(10))
        XCTAssertEqual(prepared.finishedAt, opening.addingTimeInterval(40))
        XCTAssertEqual(prepared.transcriptionSeconds, 22)
        XCTAssertNil(prepared.cloudExecutionSeconds)
        XCTAssertNil(prepared.estimatedUSD)
        XCTAssertEqual(record.episodes.first { $0.itemID == "item-failed" }?.failureReason, "workerTimedOut")
        XCTAssertEqual(record.episodes.first { $0.itemID == "item-skipped" }?.outcome, .skipped)

        let fileURL = directory.appendingPathComponent(WiltedWindowLedger.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testLegacyRecordDecodesAndReopeningKeepsReadinessModeEpisodeAndCost() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-legacy-record")
        let opening = base
        let legacy: [String: Any] = [
            "opening": opening.timeIntervalSinceReferenceDate,
            "transcriptionMode": "cloud",
            "readinessSummary": "Speech service ready",
            "episodes": [[
                "itemID": "item-a", "title": "Earlier episode", "outcome": "prepared",
                "transcriptionSeconds": 42.0, "cloudExecutionSeconds": 35.0, "estimatedUSD": 0.25,
            ]],
        ]
        let data = try JSONSerialization.data(withJSONObject: [legacy], options: [.sortedKeys])
        try WiltedBackgroundFile.write(
            data, to: directory.appendingPathComponent(WiltedWindowLedger.fileName)
        )

        let ledger = WiltedWindowLedger(directory: directory)
        _ = try ledger.open(
            opening: opening, now: opening.addingTimeInterval(10), transcriptionMode: .cloud,
            expectedMemberIDs: ["item-a", "item-b"], windowEndsAt: opening.addingTimeInterval(3_600)
        )

        let record = try XCTUnwrap(try ledger.current(opening: opening))
        XCTAssertEqual(record.transcriptionMode, .cloud)
        XCTAssertEqual(record.displayMode, .cloud)
        XCTAssertEqual(record.readinessSummary, "Speech service ready")
        XCTAssertEqual(record.expectedMembers, ["item-a", "item-b"])
        XCTAssertEqual(record.windowEndsAt, opening.addingTimeInterval(3_600))
        let episode = try XCTUnwrap(record.episodes.first)
        XCTAssertNil(episode.location)
        XCTAssertEqual(episode.title, "Earlier episode")
        XCTAssertEqual(episode.transcriptionSeconds, 42)
        XCTAssertEqual(episode.cloudExecutionSeconds, 35)
        XCTAssertEqual(episode.estimatedUSD, 0.25)
    }

    func testEpisodeTitleDropsControlsAndStaysWithinTheStoredLimit() throws {
        let ledger = WiltedWindowLedger(directory: wiltedTemporaryDirectory("window-ledger-title"))
        let opening = base
        let title = "  Episode\nTitle  " + String(repeating: "x", count: 250)
        try ledger.recordEpisode(
            opening: opening,
            episode: .init(itemID: "item-a", title: title, finishedAt: opening, outcome: .prepared),
            now: opening
        )

        let storedTitle = try XCTUnwrap(try ledger.current(opening: opening)?.episodes.first?.title)
        XCTAssertEqual(storedTitle.count, WiltedWindowLedger.maximumTitleCharacters)
        XCTAssertTrue(storedTitle.hasPrefix("EpisodeTitle"))
        XCTAssertFalse(storedTitle.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }))
    }

    func testRelaunchMidWindowAppendsToSameRecord() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-relaunch")
        let opening = base
        let first = WiltedWindowLedger(directory: directory)
        _ = try first.open(opening: opening, now: opening)
        try first.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-a", title: "First episode",
                startedAt: opening.addingTimeInterval(1), finishedAt: opening.addingTimeInterval(20),
                outcome: .prepared, transcriptionSeconds: 12
            ),
            now: opening.addingTimeInterval(20)
        )

        let relaunched = WiltedWindowLedger(directory: directory)
        _ = try relaunched.open(opening: opening, now: opening.addingTimeInterval(60))
        try relaunched.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-b", title: "Second episode",
                startedAt: opening.addingTimeInterval(61), finishedAt: opening.addingTimeInterval(80),
                outcome: .failed, failureReason: "extractionFailed", transcriptionSeconds: 4
            ),
            now: opening.addingTimeInterval(80)
        )
        let closedAt = opening.addingTimeInterval(100)
        _ = try relaunched.close(opening: opening, at: closedAt)

        let records = try relaunched.load()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.opening, opening)
        XCTAssertEqual(record.closedAt, closedAt)
        XCTAssertEqual(record.episodes.map(\.itemID), ["item-a", "item-b"])
        XCTAssertEqual(record.episodes.map(\.outcome), [.prepared, .failed])
    }

    func testSealedMembershipPersistsSoAFreshWriterClosesOnTheLastMember() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-sealed-members")
        let opening = base
        let admitting = WiltedWindowLedger(directory: directory)
        _ = try admitting.open(
            opening: opening, now: opening, expectedMemberIDs: ["item-a", "item-b"],
            windowEndsAt: opening.addingTimeInterval(3_600)
        )
        try admitting.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-a", title: "First episode",
                startedAt: opening.addingTimeInterval(10), finishedAt: opening.addingTimeInterval(40),
                outcome: .prepared, transcriptionSeconds: 22
            ),
            now: opening.addingTimeInterval(40)
        )
        XCTAssertNil(
            try admitting.current(opening: opening)?.closedAt,
            "the window stays open while a sealed member is still missing"
        )

        // A different instance, as another process or a relaunched writer, records the last member.
        let fresh = WiltedWindowLedger(directory: directory)
        let closed = try fresh.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-b", title: "Second episode",
                startedAt: opening.addingTimeInterval(45), finishedAt: opening.addingTimeInterval(80),
                outcome: .failed, failureReason: "workerTimedOut", transcriptionSeconds: 4
            ),
            now: opening.addingTimeInterval(80)
        )
        XCTAssertEqual(
            closed.closedAt, opening.addingTimeInterval(80),
            "the last distinct terminal member closes the window in the same atomic write"
        )
        let record = try XCTUnwrap(try fresh.load().first)
        XCTAssertEqual(record.episodes.count, 2)
        XCTAssertEqual(record.expectedMembers, ["item-a", "item-b"])
        XCTAssertEqual(record.windowEndsAt, opening.addingTimeInterval(3_600))
    }

    func testUnknownMembershipNeverAutoClosesAndAnEmptySealClosesAtOnce() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-unknown-membership")
        let opening = base
        let ledger = WiltedWindowLedger(directory: directory)
        _ = try ledger.open(opening: opening, now: opening)
        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-a", title: "First episode", finishedAt: opening, outcome: .prepared
            ),
            now: opening
        )
        XCTAssertNil(
            try ledger.current(opening: opening)?.closedAt,
            "a window whose membership was never sealed never closes on its own"
        )
        XCTAssertNil(
            try ledger.closeIfComplete(opening: opening, at: opening),
            "closeIfComplete refuses a window without sealed membership"
        )

        let emptyDirectory = wiltedTemporaryDirectory("window-ledger-empty-seal")
        let emptyLedger = WiltedWindowLedger(directory: emptyDirectory)
        _ = try emptyLedger.open(opening: opening, now: opening, expectedMemberIDs: [])
        let closed = try emptyLedger.closeIfComplete(opening: opening, at: opening)
        XCTAssertEqual(closed?.closedAt, opening, "an empty sealed day closes at once")
    }

    func testExpectedMembershipCannotConsumeTheLedgerByteLimit() throws {
        let ledger = WiltedWindowLedger(directory: wiltedTemporaryDirectory("window-ledger-large-members"))
        let memberIDs = (0..<1_000).map { index -> String in
            let suffix = String(index)
            return String(repeating: "x", count: 256 - suffix.count) + suffix
        }

        XCTAssertThrowsError(
            try ledger.open(opening: base, now: base, expectedMemberIDs: memberIDs)
        ) { error in
            XCTAssertEqual(error as? WiltedWindowLedger.LedgerError, .invalidRecord)
        }
        XCTAssertNil(try ledger.current(opening: base), "an oversized seal writes no ledger record")
    }

    func testInterruptedSealedWindowIsReconciledOnTheNextGenuineOpening() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-reconcile-next-opening")
        let ledger = WiltedWindowLedger(directory: directory)
        let firstOpening = base
        let firstEnd = firstOpening.addingTimeInterval(3_600)
        _ = try ledger.open(
            opening: firstOpening, now: firstOpening, expectedMemberIDs: ["item-a", "item-b"],
            windowEndsAt: firstEnd
        )
        try ledger.recordEpisode(
            opening: firstOpening,
            episode: .init(
                itemID: "item-a", title: "First episode",
                startedAt: firstOpening.addingTimeInterval(10), finishedAt: firstOpening.addingTimeInterval(40),
                outcome: .prepared, transcriptionSeconds: 22
            ),
            now: firstOpening.addingTimeInterval(40)
        )
        XCTAssertNil(try ledger.current(opening: firstOpening)?.closedAt)

        // The next day's genuine opening retires the interrupted window.
        let nextOpening = firstOpening.addingTimeInterval(86_400)
        _ = try ledger.open(
            opening: nextOpening, now: nextOpening, expectedMemberIDs: [],
            windowEndsAt: nextOpening.addingTimeInterval(3_600)
        )

        let reconciled = try XCTUnwrap(try ledger.current(opening: firstOpening))
        XCTAssertEqual(reconciled.closedAt, firstEnd, "the accurate window end closes the record")
        let missing = try XCTUnwrap(reconciled.episodes.first { $0.itemID == "item-b" })
        XCTAssertEqual(missing.outcome, .skipped)
        XCTAssertEqual(missing.failureReason, "not-started")
        XCTAssertNil(missing.startedAt)
        XCTAssertEqual(missing.finishedAt, firstEnd)
        let prepared = try XCTUnwrap(reconciled.episodes.first { $0.itemID == "item-a" })
        XCTAssertEqual(prepared.outcome, .prepared, "the recorded result is kept, never rewritten")
        XCTAssertEqual(prepared.transcriptionSeconds, 22)
        XCTAssertNil(try ledger.current(opening: nextOpening)?.closedAt, "the new opening is untouched")
    }

    func testSupersededSealedWindowIsRetiredEvenBeforeItsRecordedEnd() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-reconcile-superseded")
        let ledger = WiltedWindowLedger(directory: directory)
        let firstOpening = base
        // The saved window was changed mid-flight, so its recorded end is still far ahead.
        _ = try ledger.open(
            opening: firstOpening, now: firstOpening, expectedMemberIDs: ["item-a", "item-b"],
            windowEndsAt: firstOpening.addingTimeInterval(7 * 86_400)
        )
        try ledger.recordEpisode(
            opening: firstOpening,
            episode: .init(itemID: "item-a", title: "First episode", finishedAt: firstOpening, outcome: .skipped),
            now: firstOpening
        )
        XCTAssertNil(try ledger.current(opening: firstOpening)?.closedAt)

        let nextOpening = firstOpening.addingTimeInterval(86_400)
        _ = try ledger.open(opening: nextOpening, now: nextOpening)
        let reconciled = try XCTUnwrap(try ledger.current(opening: firstOpening))
        XCTAssertEqual(reconciled.closedAt, nextOpening, "a superseded window closes at the newer opening")
        XCTAssertEqual(
            reconciled.episodes.first { $0.itemID == "item-b" }?.outcome, .skipped,
            "the member that never ran gets a typed outcome"
        )
    }

    func testFutureOpeningCheckDoesNotSupersedeUntilThatOpeningIsGenuine() throws {
        let ledger = WiltedWindowLedger(directory: wiltedTemporaryDirectory("window-ledger-future-opening"))
        let firstOpening = base
        let firstEnd = firstOpening.addingTimeInterval(7 * 86_400)
        let futureOpening = firstOpening.addingTimeInterval(86_400)
        _ = try ledger.open(
            opening: firstOpening, now: firstOpening,
            expectedMemberIDs: ["item-a"], windowEndsAt: firstEnd
        )

        _ = try ledger.open(
            opening: futureOpening, now: firstOpening.addingTimeInterval(3_600)
        )
        XCTAssertNil(
            try ledger.current(opening: firstOpening)?.closedAt,
            "a future readiness check cannot retire the current record"
        )

        _ = try ledger.open(opening: futureOpening, now: futureOpening)
        XCTAssertEqual(
            try ledger.current(opening: firstOpening)?.closedAt, futureOpening,
            "the genuine later opening retires the interrupted record"
        )
    }

    func testWindowEndUsesTheCalendarCloseAcrossADaylightSavingJump() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try XCTUnwrap(WiltedAutomationLocalTime(hour: 1, minute: 30)),
            end: try XCTUnwrap(WiltedAutomationLocalTime(hour: 3, minute: 30))
        ))
        let opening = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 8, hour: 1, minute: 30
        )))
        let expectedEnd = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 8, hour: 3, minute: 30
        )))

        XCTAssertEqual(
            WiltedOffPeakWindowWriters.windowEnd(opening: opening, window: window, calendar: calendar),
            expectedEnd,
            "the scheduled local end is one elapsed hour after the opening across the DST jump"
        )
    }

    func testExpiredSealedWindowKeepsALateActualResultAndClosesAtItsWindowEnd() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-reconcile-late-result")
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = base
        let end = opening.addingTimeInterval(3_600)
        _ = try ledger.open(
            opening: opening, now: opening, expectedMemberIDs: ["item-a", "item-b"], windowEndsAt: end
        )
        try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-a", title: "First episode", finishedAt: opening.addingTimeInterval(120),
                outcome: .prepared
            ),
            now: opening.addingTimeInterval(120)
        )
        XCTAssertNil(try ledger.current(opening: opening)?.closedAt)

        // Long past the window's end, a late result for the second member arrives.
        let late = opening.addingTimeInterval(7_200)
        let record = try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-b", title: "Second episode",
                startedAt: opening.addingTimeInterval(600), finishedAt: late,
                outcome: .failed, failureReason: "workerTimedOut"
            ),
            now: late
        )
        XCTAssertEqual(record.closedAt, end, "the record closes at its accurate window end, not at the late write")
        let stored = try XCTUnwrap(try ledger.current(opening: opening))
        XCTAssertEqual(stored.episodes.count, 2)
        let second = try XCTUnwrap(stored.episodes.first { $0.itemID == "item-b" })
        XCTAssertEqual(second.outcome, .failed, "the actual late result is kept, not a fabricated skip")
        XCTAssertEqual(second.failureReason, "workerTimedOut")
    }

    func testCloseIfCompleteDurablySavesEarlierExpiryReconciliationBeforeReturning() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-close-reconcile")
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = base
        let end = opening.addingTimeInterval(3_600)
        _ = try ledger.open(
            opening: opening, now: opening, expectedMemberIDs: ["item-a"], windowEndsAt: end
        )

        XCTAssertNil(
            try ledger.closeIfComplete(opening: opening, at: end.addingTimeInterval(1)),
            "expiry reconciliation closes the record without claiming a complete member result"
        )

        let record = try XCTUnwrap(try ledger.current(opening: opening))
        XCTAssertEqual(record.closedAt, end)
        XCTAssertEqual(record.episodes.map(\.itemID), ["item-a"])
        XCTAssertEqual(record.episodes.first?.outcome, .skipped)
        XCTAssertEqual(record.episodes.first?.failureReason, "not-started")
    }

    func testDuplicateAndLateResultsKeepOneRowPerMember() throws {
        let directory = wiltedTemporaryDirectory("window-ledger-duplicate-results")
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = base
        _ = try ledger.open(
            opening: opening, now: opening, expectedMemberIDs: ["item-a"],
            windowEndsAt: opening.addingTimeInterval(3_600)
        )
        let first = try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-a", title: "Only episode",
                startedAt: opening.addingTimeInterval(10), finishedAt: opening.addingTimeInterval(40),
                outcome: .prepared, transcriptionSeconds: 22
            ),
            now: opening.addingTimeInterval(40)
        )
        XCTAssertEqual(first.closedAt, opening.addingTimeInterval(40))

        // A duplicate result replaces the row; the window never closes twice.
        let duplicate = try ledger.recordEpisode(
            opening: opening,
            episode: .init(
                itemID: "item-a", title: "Only episode",
                startedAt: opening.addingTimeInterval(10), finishedAt: opening.addingTimeInterval(50),
                outcome: .failed, failureReason: "workerTimedOut", transcriptionSeconds: 30
            ),
            now: opening.addingTimeInterval(50)
        )
        XCTAssertEqual(duplicate.closedAt, opening.addingTimeInterval(40), "a late result never re-closes or reopens the window")

        let stored = try XCTUnwrap(try ledger.current(opening: opening))
        XCTAssertEqual(stored.episodes.count, 1, "one member keeps exactly one row")
        XCTAssertEqual(stored.episodes.first?.outcome, .failed, "the newest result wins")
    }

    func testWritersAdmitOnceAndAnyWriterClosesOnTheLastMember() async throws {
        let directory = wiltedTemporaryDirectory("window-ledger-writers-seam")
        let opening = base
        await WiltedOffPeakWindowWriters.admit(
            directory: directory, opening: opening, now: opening,
            memberIDs: ["item-a", "item-b"], windowEndsAt: opening.addingTimeInterval(3_600)
        )
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: directory, opening: opening, itemID: "item-a", title: "First episode",
            startedAt: opening.addingTimeInterval(10), finishedAt: opening.addingTimeInterval(40),
            outcome: .prepared, transcriptionSeconds: 22
        )
        await WiltedOffPeakWindowWriters.recordEpisode(
            directory: directory, opening: opening, itemID: "item-b", title: "Second episode",
            startedAt: opening.addingTimeInterval(45), finishedAt: opening.addingTimeInterval(80),
            outcome: .prepared, transcriptionSeconds: 30
        )

        let ledger = WiltedWindowLedger(directory: directory)
        let record = try XCTUnwrap(try ledger.current(opening: opening))
        XCTAssertEqual(record.closedAt, opening.addingTimeInterval(80))
        XCTAssertEqual(record.expectedMembers, ["item-a", "item-b"])
        XCTAssertEqual(record.episodes.map(\.itemID).sorted(), ["item-a", "item-b"])
    }

    func testOldRecordsKeepTheirSealedMembershipUntilRetentionPrunesThem() throws {
        let ledger = WiltedWindowLedger(directory: wiltedTemporaryDirectory("window-ledger-old-members"))
        let old = base
        _ = try ledger.open(
            opening: old, now: old, expectedMemberIDs: ["item-a"],
            windowEndsAt: old.addingTimeInterval(3_600)
        )
        try ledger.recordEpisode(
            opening: old,
            episode: .init(itemID: "item-a", title: "Old", finishedAt: old, outcome: .prepared),
            now: old
        )
        // Fifteen days later, a new opening prunes the old record by retention.
        let recent = old.addingTimeInterval(15 * 24 * 60 * 60)
        _ = try ledger.open(opening: recent, now: recent)
        XCTAssertEqual(try ledger.load().map(\.opening), [recent])
    }

    func testOldOrExcessRecordsArePrunedAndCorruptFileIsReplaced() throws {
        let oldDirectory = wiltedTemporaryDirectory("window-ledger-prune-age")
        let oldLedger = WiltedWindowLedger(directory: oldDirectory)
        let oldOpening = base
        _ = try oldLedger.open(opening: oldOpening, now: oldOpening)
        try oldLedger.recordEpisode(
            opening: oldOpening,
            episode: .init(itemID: "old", title: "Old", finishedAt: oldOpening, outcome: .prepared),
            now: oldOpening
        )
        let newOpening = oldOpening.addingTimeInterval(15 * 24 * 60 * 60)
        _ = try oldLedger.open(opening: newOpening, now: newOpening)
        let agePruned = try oldLedger.load()
        XCTAssertEqual(agePruned.map(\.opening), [newOpening])

        let capDirectory = wiltedTemporaryDirectory("window-ledger-prune-count")
        let capLedger = WiltedWindowLedger(directory: capDirectory)
        for index in 0..<70 {
            let opening = base.addingTimeInterval(Double(index) * 60)
            _ = try capLedger.open(opening: opening, now: base.addingTimeInterval(70 * 60))
        }
        let capped = try capLedger.load()
        XCTAssertEqual(capped.count, 64)
        XCTAssertEqual(capped.first?.opening, base.addingTimeInterval(69 * 60))
        XCTAssertEqual(capped.last?.opening, base.addingTimeInterval(6 * 60))
        let size = try FileManager.default.attributesOfItem(
            atPath: capDirectory.appendingPathComponent(WiltedWindowLedger.fileName).path
        )[.size] as? NSNumber
        XCTAssertLessThanOrEqual(size?.intValue ?? 0, WiltedWindowLedger.maximumBytes)

        for corrupt in [Data("not a window ledger".utf8), Data(repeating: 0x7b, count: 300 * 1024)] {
            let corruptDirectory = wiltedTemporaryDirectory("window-ledger-corrupt")
            let fileURL = corruptDirectory.appendingPathComponent(WiltedWindowLedger.fileName)
            try WiltedBackgroundFile.write(corrupt, to: fileURL)
            let ledger = WiltedWindowLedger(directory: corruptDirectory)
            let opening = base
            _ = try ledger.open(opening: opening, now: opening)
            try ledger.recordEpisode(
                opening: opening,
                episode: .init(
                    itemID: "recovered", title: "Recovered", finishedAt: opening,
                    outcome: .prepared
                ),
                now: opening
            )
            let records = try ledger.load()
            XCTAssertEqual(records.count, 1)
            XCTAssertEqual(records.first?.episodes.map(\.itemID), ["recovered"])
            XCTAssertEqual(records.first?.opening, opening)
        }
    }

    func testForegroundAndAfterQuitWritersRecordIntoTheSameWindowRecord() async throws {
        let directory = wiltedTemporaryDirectory("window-ledger-writers")
        // The foreground writer stamps outcomes with the real clock, so the
        // window brackets the current time: it opened 30 minutes ago.
        let localNow = Date()
        let startDate = localNow.addingTimeInterval(-30 * 60)
        let endDate = localNow.addingTimeInterval(210 * 60)
        func localTime(_ date: Date) throws -> WiltedAutomationLocalTime {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            return try XCTUnwrap(WiltedAutomationLocalTime(
                hour: try XCTUnwrap(parts.hour), minute: try XCTUnwrap(parts.minute)
            ))
        }
        let window = try XCTUnwrap(WiltedAutomationOffPeakWindow(
            start: try localTime(startDate), end: try localTime(endDate)
        ))
        let opening = try XCTUnwrap(WiltedOffPeakSchedule.currentOpening(
            for: window, at: localNow, calendar: .current
        ))
        let store = try LocalLibraryStore(url: directory.appendingPathComponent("library.sqlite"))
        let preferences = WiltedMacTestPreferences.ephemeral()
        let runner = WiltedBackgroundNoOpPreparationRunner(directory: directory)
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: directory,
            podcastPipelineRunnerFactory: { [runner] in runner },
            preferences: preferences, backgroundExecution: true
        )
        addTeardownBlock { [model] in await model.close() }
        model.store = store
        let settings = WiltedAutomationSettings(
            refreshPolicy: .manual, downloadPolicy: .manual,
            processingPolicy: .offPeak(window), transcriptPolicy: .noLocalSTT, removeAds: false
        )
        model.setAutomationSettings(settings)
        model.configurePreparationPipeline(store, background: false)

        let feedURL = try XCTUnwrap(URL(string: "https://feeds.example.test/window-ledger.xml"))
        let feedID = try ItemID.derivePodcastFeed(from: feedURL)
        let created = Timestamp(opening.addingTimeInterval(-3600))
        try await store.save(feed: PodcastFeed(
            itemID: feedID, canonicalURL: feedURL, title: "Window fixture", createdAt: created
        ))
        try await store.save(subscription: PodcastSubscription(feedID: feedID, subscribedAt: created))
        let policy = PodcastPreparationPolicySnapshot(transcriptPolicy: .noLocalSTT, removeAds: false)
        let policyData = try JSONEncoder().encode(policy)
        let processingData = try XCTUnwrap(WiltedMacModel.encodeOffPeakProcessingPolicy(
            .offPeak(window), admittedAt: opening
        ))

        func seed(_ guid: String) async throws -> (id: ItemID, contentHash: String) {
            let enclosure = try XCTUnwrap(URL(string: "https://media.example.test/\(guid).mp3"))
            let id = try ItemID.derivePodcastEpisode(
                feedURL: feedURL, rssGUID: guid, enclosureURL: enclosure
            )
            try await WiltedBackgroundPreparationFixture.seedDownloadedEpisode(
                episodeID: id, guid: guid, feedID: feedID, feedURL: feedURL, enclosureURL: enclosure,
                directory: directory, store: store, created: Timestamp(opening.addingTimeInterval(-120))
            )
            let download = try await store.download(for: id)
            let hash = try XCTUnwrap(download?.contentHash)
            return (id, hash)
        }
        func member(_ id: ItemID, sequence: Int, hash: String) -> WiltedOffPeakBatch.Member {
            WiltedOffPeakBatch.Member(
                episodeID: id.rawValue, requestSequence: sequence,
                attemptCount: 0, contentHash: hash
            )
        }
        func issue(_ id: ItemID, sequence: Int) async throws {
            _ = try await store.issueWorkTicket(
                kind: .podcastPreparation, subjectID: id.rawValue,
                policySnapshot: policyData, processingPolicy: processingData,
                requestedAt: Timestamp(opening.addingTimeInterval(-60)),
                requestSequence: sequence
            )
        }

        let first = try await seed("foreground-episode")
        let second = try await seed("after-quit-episode")
        try await issue(first.id, sequence: 1)
        let batchLedger = WiltedOffPeakLedger(directory: directory)
        _ = try batchLedger.signal(opening: opening, window: window, now: localNow, calendar: .current)
        let members = [
            member(first.id, sequence: 1, hash: first.contentHash),
            member(second.id, sequence: 2, hash: second.contentHash),
        ]
        XCTAssertTrue(try batchLedger.seal(
            opening: opening, window: window, members: members, now: localNow, calendar: .current
        ))

        await model.reloadLibraryRowsForTesting()
        let ledger = WiltedWindowLedger(directory: directory)
        try await model.runOffPeakOpening(
            opening, session: nil, now: { Date() }
        )
        let deadline = ContinuousClock.now + .seconds(20)
        var foregroundRecord: WiltedWindowRecord?
        while ContinuousClock.now < deadline {
            foregroundRecord = try? ledger.current(opening: opening)
            if foregroundRecord?.episodes.contains(where: {
                $0.itemID == first.id.rawValue && $0.outcome == .prepared
            }) == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(
            foregroundRecord?.episodes.first { $0.itemID == first.id.rawValue }?.outcome,
            .prepared, "the foreground writer records the first episode: \(String(describing: foregroundRecord?.episodes))"
        )
        XCTAssertNil(foregroundRecord?.closedAt, "the window stays open while a member is pending")

        try await issue(second.id, sequence: 2)
        await model.reloadLibraryRowsForTesting()
        let session = WiltedBackgroundSession(directory: directory, enabled: { true })
        try await model.runOffPeakOpening(
            opening, session: session, now: { Date() }
        )

        let records = try ledger.load()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.opening, opening)
        XCTAssertEqual(Set(record.episodes.map(\.itemID)), [first.id.rawValue, second.id.rawValue])
        XCTAssertTrue(record.episodes.allSatisfy { $0.outcome == .prepared })
        XCTAssertTrue(record.episodes.allSatisfy { $0.location == .local })
        XCTAssertNotNil(record.closedAt, "the after-Quit writer closes the same record")
    }

    func testArchiveKeepsNoticeWindowAndDropsOtherNoticeCategories() async throws {
        let directory = wiltedTemporaryDirectory("window-log-archive")
        let file = WiltedMacRotatingLogFile(
            url: directory.appendingPathComponent("wilted.log"),
            maximumBytes: 100_000, backupCount: 2
        )
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func entry(
            _ marker: String, level: WiltedMacLogArchiveEntry.Level,
            category: String, offset: TimeInterval
        ) -> WiltedMacLogArchiveEntry {
            WiltedMacLogArchiveEntry(
                date: start.addingTimeInterval(offset), level: level,
                subsystem: "com.zerodelta.wilted.mac", category: category,
                components: [.init(literal: marker, placeholder: "", argument: .none)]
            )
        }
        let windowNotice = entry("window-notice-marker", level: .notice, category: "Window", offset: 0)
        let otherNotice = entry("other-notice-marker", level: .notice, category: "OffPeak", offset: 1)
        let windowDebug = entry("window-debug-marker", level: .debug, category: "Window", offset: 2)
        let entries = [windowNotice, otherNotice, windowDebug]
        let archive = WiltedMacLogArchive(file: file, source: { _ in entries })

        let count = await archive.archivePass()

        XCTAssertEqual(count, 1)
        let rendered = try String(contentsOf: file.url, encoding: .utf8)
        XCTAssertTrue(rendered.contains("window-notice-marker"))
        XCTAssertTrue(rendered.contains(" notice "))
        XCTAssertFalse(rendered.contains("other-notice-marker"))
        XCTAssertFalse(rendered.contains("window-debug-marker"))
        XCTAssertNotNil(WiltedMacLogLine.render(windowNotice))
        XCTAssertNil(WiltedMacLogLine.render(otherNotice))
    }

    func testHeldLockFailsWindowWriteExplicitlyAfterRetries() async throws {
        let directory = wiltedTemporaryDirectory("window-ledger-held-lock")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard case let .acquired(lock) = try WiltedBackgroundFileLock.acquire(
            directory: directory, name: WiltedWindowLedger.lockName, nonblocking: true
        ) else {
            return XCTFail("fixture must hold the window ledger lock")
        }
        defer { lock.release() }
        let ledger = WiltedWindowLedger(directory: directory)
        let opening = base
        do {
            _ = try await ledger.perform { try $0.open(opening: opening, now: opening) }
            XCTFail("a held lock must fail the write explicitly")
        } catch {
            XCTAssertEqual(error as? WiltedWindowLedger.LedgerError, .lockUnavailable)
        }
    }
}
