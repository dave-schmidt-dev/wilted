import Foundation
import Darwin
import XCTest
@testable import WiltedMac

final class WiltedBackgroundHistoryTests: XCTestCase {
    @MainActor
    func testHistorySurvivesReloadAndFinishingReplacesTheRunningEvent() throws {
        let directory = wiltedTemporaryDirectory("background-history-reload")
        let history = WiltedBackgroundHistory(directory: directory)
        let id = UUID()
        let started = Date(timeIntervalSince1970: 1_765_000_000)
        try history.record(.init(id: id, kind: .episode, title: "Field Notes", startedAt: started, outcome: .running))
        try history.record(.init(
            id: id, kind: .episode, title: "Field Notes", startedAt: started,
            finishedAt: started.addingTimeInterval(185), outcome: .completed, afterQuit: false
        ))

        let reopened = try WiltedBackgroundHistory(directory: directory).load()
        XCTAssertEqual(reopened.count, 1)
        XCTAssertEqual(reopened[0].id, id)
        XCTAssertEqual(reopened[0].outcome, .completed)
        XCTAssertEqual(reopened[0].runModeTitle, "While open")
        XCTAssertEqual(reopened[0].durationTitle, "3 min")
    }

    @MainActor
    func testSameDaySkippedCheckCollapsesByJobAndReason() throws {
        let directory = wiltedTemporaryDirectory("background-history-skips")
        let history = WiltedBackgroundHistory(directory: directory)
        let start = Calendar.current.startOfDay(for: Date())
        let first = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Field Notes", startedAt: start.addingTimeInterval(3_600),
            outcome: .skipped, reason: .outsideWindow
        )
        let second = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Field Notes", startedAt: start.addingTimeInterval(7_200),
            outcome: .skipped, reason: .outsideWindow
        )
        try history.record(first)
        let file = directory.appendingPathComponent("background-processing-history.json")
        let originalFileNumber = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        )
        try history.record(second)

        let rows = try history.load()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].id, first.id)
        XCTAssertEqual(rows[0].startedAt, first.startedAt)
        XCTAssertEqual(rows[0].reason, .outsideWindow)
        let finalFileNumber = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(finalFileNumber, originalFileNumber, "duplicate ticks must not rewrite the ledger")
    }

    @MainActor
    func testCoalescedSkipRemovesItsOwnRunningRow() throws {
        let history = WiltedBackgroundHistory(directory: wiltedTemporaryDirectory("background-history-skip-terminal"))
        let start = Calendar.current.startOfDay(for: Date())
        let existingSkip = WiltedBackgroundHistory.Event(
            kind: .episode, title: "Field Notes", startedAt: start.addingTimeInterval(3_600),
            outcome: .skipped, reason: .outsideWindow
        )
        let runningID = UUID()
        let running = WiltedBackgroundHistory.Event(
            id: runningID, kind: .episode, title: "Field Notes", startedAt: start.addingTimeInterval(7_000),
            outcome: .running
        )
        let coalescedSkip = WiltedBackgroundHistory.Event(
            id: runningID, kind: .episode, title: "Field Notes", startedAt: start.addingTimeInterval(7_200),
            outcome: .skipped, reason: .outsideWindow
        )
        try history.record(existingSkip)
        try history.record(running)
        try history.record(coalescedSkip)

        let rows = try history.load()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].id, existingSkip.id)
        XCTAssertEqual(rows[0].outcome, .skipped)
        XCTAssertFalse(rows.contains { $0.id == runningID && $0.outcome == .running })
    }

    @MainActor
    func testForegroundReconcileOnlyInterruptsAbandonedWhileOpenRuns() throws {
        let history = WiltedBackgroundHistory(directory: wiltedTemporaryDirectory("background-history-reconcile"))
        let started = Date(timeIntervalSince1970: 1_765_000_000)
        let finished = started.addingTimeInterval(180)
        let afterQuit = WiltedBackgroundHistory.Event(
            kind: .episode, startedAt: started, outcome: .running, afterQuit: true
        )
        let foreground = WiltedBackgroundHistory.Event(
            kind: .episode, startedAt: started, outcome: .running, afterQuit: false
        )
        let terminal = WiltedBackgroundHistory.Event(
            kind: .report, startedAt: started, finishedAt: finished, outcome: .failed,
            reason: .processingFailed, afterQuit: false
        )
        for event in [afterQuit, foreground, terminal] { try history.record(event) }
        let recoveredAt = finished.addingTimeInterval(30)

        try history.reconcileForegroundRuns(at: recoveredAt)
        try history.reconcileForegroundRuns(at: recoveredAt.addingTimeInterval(30))

        let rows = try history.load()
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        XCTAssertEqual(byID[foreground.id]?.outcome, .interrupted)
        XCTAssertEqual(byID[foreground.id]?.reason, .interrupted)
        XCTAssertEqual(byID[foreground.id]?.finishedAt, recoveredAt)
        XCTAssertEqual(byID[afterQuit.id]?.outcome, .running)
        XCTAssertNil(byID[afterQuit.id]?.finishedAt)
        XCTAssertEqual(byID[terminal.id]?.outcome, .failed)
        XCTAssertEqual(byID[terminal.id]?.finishedAt, finished)
        XCTAssertEqual(byID[terminal.id]?.reason, .processingFailed)
    }

    @MainActor
    func testLoadLeavesCorruptHistoryUntouched() throws {
        let directory = wiltedTemporaryDirectory("background-history-corrupt")
        let file = directory.appendingPathComponent("background-processing-history.json")
        let corrupt = "not valid history"
        try WiltedBackgroundFile.write(Data(corrupt.utf8), to: file)

        let history = WiltedBackgroundHistory(directory: directory)
        XCTAssertThrowsError(try history.load())
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), corrupt)
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
            Set([file.lastPathComponent, "background-processing-history.lock"])
        )
    }

    @MainActor
    func testRecordQuarantinesMalformedHistoryAndStartsANewLedger() throws {
        let directory = wiltedTemporaryDirectory("background-history-recover-malformed")
        let file = directory.appendingPathComponent("background-processing-history.json")
        let corrupt = Data("not valid history".utf8)
        try WiltedBackgroundFile.write(corrupt, to: file)

        let history = WiltedBackgroundHistory(directory: directory)
        try history.record(.init(kind: .report, startedAt: Date(), outcome: .completed))

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let quarantineName = try XCTUnwrap(names.first { $0.hasPrefix(file.lastPathComponent + ".recovered-") })
        let quarantine = directory.appendingPathComponent(quarantineName)
        XCTAssertEqual(try Data(contentsOf: quarantine), corrupt)
        XCTAssertEqual(
            (try FileManager.default.attributesOfItem(atPath: quarantine.path)[.posixPermissions] as? NSNumber)?.intValue,
            0o600
        )
        let rows = try history.load()
        let notice = try XCTUnwrap(rows.first { $0.reason == .historyRecovered })
        XCTAssertEqual(notice.displayTitle, "Processing history reset")
        XCTAssertEqual(notice.outcome, .completed)
        XCTAssertTrue(rows.contains { $0.kind == .report && $0.outcome == .completed })
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 128 * 1024)
    }

    @MainActor
    func testRecoveryQuarantinesOversizedHistoryWithoutLosingItsBytes() throws {
        let directory = wiltedTemporaryDirectory("background-history-recover-oversized")
        let file = directory.appendingPathComponent("background-processing-history.json")
        let oversized = Data(repeating: 0x41, count: 128 * 1024 + 1)
        try WiltedBackgroundFile.write(oversized, to: file)

        let history = WiltedBackgroundHistory(directory: directory)
        let rows = try history.loadForRecovery(afterQuit: true)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].reason, .historyRecovered)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let quarantineName = try XCTUnwrap(names.first { $0.hasPrefix(file.lastPathComponent + ".recovered-") })
        let quarantine = directory.appendingPathComponent(quarantineName)
        XCTAssertEqual(try Data(contentsOf: quarantine), oversized)
        XCTAssertEqual(
            (try FileManager.default.attributesOfItem(atPath: quarantine.path)[.posixPermissions] as? NSNumber)?.intValue,
            0o600
        )
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 128 * 1024)
    }

    @MainActor
    func testRecoveryDoesNotQuarantineRegularFileWhenReadFails() throws {
        if geteuid() == 0 { throw XCTSkip("permission-denial check requires a non-root test process") }
        let directory = wiltedTemporaryDirectory("background-history-recover-io-failure")
        let file = directory.appendingPathComponent("background-processing-history.json")
        let bytes = Data("private bytes".utf8)
        try WiltedBackgroundFile.write(bytes, to: file)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o000)], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: file.path) }

        let history = WiltedBackgroundHistory(directory: directory)
        XCTAssertThrowsError(try history.record(.init(kind: .report, startedAt: Date(), outcome: .completed))) {
            XCTAssertEqual($0 as? WiltedBackgroundHistory.HistoryError, .unreadable)
        }
        XCTAssertThrowsError(try history.loadForRecovery(afterQuit: true)) {
            XCTAssertEqual($0 as? WiltedBackgroundHistory.HistoryError, .unreadable)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(file.lastPathComponent + ".recovered-") })
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    @MainActor
    func testRecoveryRefusesSymbolicLinkHistoryPath() throws {
        let directory = wiltedTemporaryDirectory("background-history-unsafe-path")
        let target = directory.appendingPathComponent("saved-history.json")
        let file = directory.appendingPathComponent("background-processing-history.json")
        let corrupt = Data("not valid history".utf8)
        try corrupt.write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)

        let history = WiltedBackgroundHistory(directory: directory)
        XCTAssertThrowsError(try history.record(.init(kind: .report, startedAt: Date(), outcome: .completed))) {
            XCTAssertEqual($0 as? WiltedBackgroundHistory.HistoryError, .unreadable)
        }
        XCTAssertEqual(try Data(contentsOf: target), corrupt)
        XCTAssertTrue(try FileManager.default.destinationOfSymbolicLink(atPath: file.path).hasSuffix(target.lastPathComponent))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(file.lastPathComponent + ".recovered-") })
    }

    @MainActor
    func testLoadForRecoveryPreservesRunningRowsForTicketRecovery() throws {
        let directory = wiltedTemporaryDirectory("background-history-recovery-runs")
        let history = WiltedBackgroundHistory(directory: directory)
        let started = Date(timeIntervalSince1970: 1_765_000_000)
        let afterQuit = WiltedBackgroundHistory.Event(kind: .episode, startedAt: started, outcome: .running, afterQuit: true)
        let whileOpen = WiltedBackgroundHistory.Event(kind: .report, startedAt: started, outcome: .running, afterQuit: false)
        try history.record(afterQuit)
        try history.record(whileOpen)

        let recovered = try history.loadForRecovery(afterQuit: false)
        let byID = Dictionary(uniqueKeysWithValues: recovered.map { ($0.id, $0) })
        XCTAssertEqual(byID[whileOpen.id]?.outcome, .running)
        XCTAssertNil(byID[whileOpen.id]?.finishedAt)
        XCTAssertEqual(byID[afterQuit.id]?.outcome, .running)
        XCTAssertNil(byID[afterQuit.id]?.finishedAt)
    }

    @MainActor
    func testLockContentionReturnsWithinShortBound() throws {
        let directory = wiltedTemporaryDirectory("background-history-lock")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent("background-processing-history.lock")
        let descriptor = lockURL.path.withCString { Darwin.open($0, O_CREAT | O_RDWR | O_CLOEXEC, mode_t(0o600)) }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { _ = flock(descriptor, LOCK_UN); _ = Darwin.close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)

        let started = DispatchTime.now().uptimeNanoseconds
        XCTAssertThrowsError(try WiltedBackgroundHistory(directory: directory).load()) {
            XCTAssertEqual($0 as? WiltedBackgroundHistory.HistoryError, .lockUnavailable)
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - started
        XCTAssertLessThan(elapsed, 250_000_000, "lock contention must not stall the caller")
    }

    @MainActor
    func testPrivateAtomicFileWriteOverwritesAndCleansUpOnFailure() throws {
        let directory = wiltedTemporaryDirectory("background-file-write")
        let file = directory.appendingPathComponent("history.json")
        try WiltedBackgroundFile.write(Data("first".utf8), to: file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "first")
        var permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: file.path)
        try WiltedBackgroundFile.write(Data("replacement".utf8), to: file)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "replacement")
        permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600, "replacement must never inherit permissive old mode bits")

        let blockedDestination = directory.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blockedDestination, withIntermediateDirectories: true)
        XCTAssertThrowsError(try WiltedBackgroundFile.write(Data("partial".utf8), to: blockedDestination))
        let children = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertEqual(children, Set([file.lastPathComponent, blockedDestination.lastPathComponent]))
    }

    @MainActor
    func testHistoryRedactsURLsAndBoundsRowsAndFileSize() throws {
        let directory = wiltedTemporaryDirectory("background-history-bounds")
        let history = WiltedBackgroundHistory(directory: directory)
        let base = Date(timeIntervalSince1970: 1_765_000_000)
        let reportID = UUID()
        try history.record(.init(
            id: reportID, kind: .report, title: "Daily report https://private.example/report /Users/fixture/private",
            startedAt: base, outcome: .running
        ))
        let file = directory.appendingPathComponent("background-processing-history.json")
        let initialFile = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(initialFile.contains("private.example"))
        XCTAssertFalse(initialFile.contains("/Users/fixture"))
        var permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: file.path)
        try history.record(.init(
            id: reportID, kind: .report, title: "Daily report https://private.example/report /Users/fixture/private",
            startedAt: base, finishedAt: base.addingTimeInterval(120), outcome: .completed
        ))
        permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600, "history replacement must restore private mode atomically")
        for index in 1...280 {
            try history.record(.init(
                kind: .episode, startedAt: base.addingTimeInterval(TimeInterval(index * 60)), outcome: .completed
            ))
        }

        let rows = try history.load()
        XCTAssertEqual(rows.count, 256)
        XCTAssertFalse(rows.contains { $0.displayTitle.contains("https://") || $0.displayTitle.contains("/Users/") })
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 128 * 1024)
    }
}
