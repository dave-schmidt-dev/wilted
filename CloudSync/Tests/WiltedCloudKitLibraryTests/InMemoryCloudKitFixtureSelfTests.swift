import CloudKit
import WiltedCloudKit
import WiltedCloudKitTestSupport
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// The fixture honours the CloudKit behaviour the transport tests rely on: change tags, conflicts
/// that carry the server record, all-or-nothing batches and scripted faults.
final class InMemoryCloudKitFixtureSelfTests: XCTestCase {
    private let zone = LibraryRecordMapper().zoneID

    private func record(_ name: String, _ text: String) -> CKRecord {
        let record = CKRecord(recordType: "Fixture", recordID: CKRecord.ID(recordName: name, zoneID: zone))
        record["text"] = text as CKRecordValue
        return record
    }

    /// The outcome of one send as the driver reports it.
    private struct Sent {
        var saved: [CKRecord] = []
        var failed: [CloudKitRecordFailure] = []
        var failedDeletes: [CKRecord.ID: CKError] = [:]
    }

    private func send(_ records: [CKRecord], atomic: Bool, via driver: InMemoryCloudKitDriver,
                      deletes: [CKRecord.ID] = []) async throws -> Sent {
        let stream = await driver.events
        let ids = records.map(\.recordID)
        try await driver.ensureZone()
        if atomic {
            try await driver.sendChangesAtomically(saves: ids, deletes: deletes)
        } else {
            await driver.addPendingRecordZoneChanges(ids.map { .saveRecord($0) } + deletes.map { .deleteRecord($0) })
            try await driver.sendChanges()
        }
        var sent = Sent()
        for await event in stream {
            switch event {
            case let .sent(saved, failed, _, failedDeletes): sent = Sent(saved: saved, failed: failed, failedDeletes: failedDeletes)
            case .sendCompleted: return sent
            default: continue
            }
        }
        return sent
    }

    private func device(_ server: InMemoryCloudKitServer, providing records: [CKRecord]) -> InMemoryCloudKitDriver {
        let byID = Dictionary(records.map { ($0.recordID, $0) }, uniquingKeysWith: { $1 })
        return InMemoryCloudKitDriver(server: server, zoneID: zone, recordProvider: { byID[$0] })
    }

    func testACreateOfAnExistingRecordReturnsServerRecordChangedCarryingTheServerCopy() async throws {
        let server = InMemoryCloudKitServer()
        let first = record("r", "first")
        let second = record("r", "second")
        let saved = try await send([first], atomic: false, via: device(server, providing: [first]))
        XCTAssertEqual(saved.saved.first?["text"] as? String, "first")
        XCTAssertNotNil(saved.saved.first?.recordChangeTag, "the server stamps a change tag")

        let duplicate = try await send([second], atomic: false, via: device(server, providing: [second]))
        XCTAssertTrue(duplicate.saved.isEmpty)
        let error = try XCTUnwrap(duplicate.failed.first?.error as? CKError)
        XCTAssertEqual(error.code, .serverRecordChanged)
        XCTAssertEqual(error.serverRecord?["text"] as? String, "first", "the conflict carries the server's copy")
        let stored = await server.record(for: first.recordID)
        XCTAssertEqual(stored?["text"] as? String, "first", "the conflicting create changed nothing")
    }

    func testAStaleSaveReturnsServerRecordChangedAndAFreshOneSucceeds() async throws {
        let server = InMemoryCloudKitServer()
        let original = record("r", "v1")
        let first = try await send([original], atomic: false, via: device(server, providing: [original]))
        let created = try XCTUnwrap(first.saved.first)

        let newer = try XCTUnwrap(created.copy() as? CKRecord)
        newer["text"] = "v2" as CKRecordValue
        let updated = try await send([newer], atomic: false, via: device(server, providing: [newer]))
        XCTAssertEqual(updated.saved.first?["text"] as? String, "v2")
        XCTAssertNotEqual(updated.saved.first?.recordChangeTag, created.recordChangeTag, "every save moves the tag")

        let stale = try XCTUnwrap(created.copy() as? CKRecord)
        stale["text"] = "stale" as CKRecordValue
        let rejected = try await send([stale], atomic: false, via: device(server, providing: [stale]))
        let error = try XCTUnwrap(rejected.failed.first?.error as? CKError)
        XCTAssertEqual(error.code, .serverRecordChanged)
        XCTAssertEqual(error.serverRecord?["text"] as? String, "v2")
        XCTAssertEqual(error.serverRecord?.recordChangeTag, updated.saved.first?.recordChangeTag)
    }

    func testAnAtomicBatchWithOneConflictChangesNothingAndFailsTheRestWithBatchRequestFailed() async throws {
        let server = InMemoryCloudKitServer()
        let existing = record("existing", "v1")
        _ = try await send([existing], atomic: false, via: device(server, providing: [existing]))

        let fresh = record("fresh", "new")
        let clash = record("existing", "clash")
        let batch = try await send([fresh, clash], atomic: true, via: device(server, providing: [fresh, clash]))
        XCTAssertTrue(batch.saved.isEmpty)
        let codes = Dictionary(uniqueKeysWithValues: batch.failed.compactMap { failure in
            (failure.record.recordID.recordName, (failure.error as? CKError)?.code)
        })
        XCTAssertEqual(codes["existing"], .serverRecordChanged)
        XCTAssertEqual(codes["fresh"], .batchRequestFailed)
        let freshOnServer = await server.record(for: fresh.recordID)
        XCTAssertNil(freshOnServer, "nothing applied")
    }

    func testAnAtomicBatchThatSucceedsAppliesEverySaveAndDelete() async throws {
        let server = InMemoryCloudKitServer()
        let doomed = record("doomed", "x")
        _ = try await send([doomed], atomic: false, via: device(server, providing: [doomed]))
        let one = record("one", "1"), two = record("two", "2")
        let batch = try await send([one, two], atomic: true, via: device(server, providing: [one, two]), deletes: [doomed.recordID])
        XCTAssertEqual(Set(batch.saved.map(\.recordID.recordName)), ["one", "two"])
        let names = await server.records().map(\.recordID.recordName)
        XCTAssertEqual(names, ["one", "two"])
    }

    func testAScriptedRateLimitCarriesItsRetryAfterAndClears() async throws {
        let server = InMemoryCloudKitServer()
        let driver = device(server, providing: [])
        await server.scriptRateLimit(retryAfterSeconds: 7)
        do {
            try await driver.fetchChanges()
            XCTFail("expected the scripted rate limit")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .requestRateLimited)
            XCTAssertEqual(error.retryAfterSeconds, 7)
        }
        try await driver.ensureZone()
        try await driver.fetchChanges()
    }

    func testAZoneResetMakesAnExistingCursorFailWithZoneNotFound() async throws {
        let server = InMemoryCloudKitServer()
        let driver = device(server, providing: [])
        try await driver.ensureZone()
        try await driver.fetchChanges()
        await server.resetZone(zone)
        do {
            try await driver.fetchChanges()
            XCTFail("expected zoneNotFound")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .zoneNotFound)
        }
    }

    func testAnOwnerSwitchIsReportedToEveryConnectedDriver() async throws {
        let server = InMemoryCloudKitServer()
        let driver = device(server, providing: [])
        let stream = await driver.events
        await server.switchOwner(to: "sha256:other")
        var seen: CloudKitAccountChangeType?
        for await event in stream {
            if case let .accountChanged(type, _) = event { seen = type; break }
        }
        XCTAssertEqual(seen, .switchAccounts)
        let identity = try await driver.currentAccountIdentity()
        XCTAssertEqual(identity?.currentOwnerToken, "sha256:other")
    }

    func testTheCountingDriverCountsEveryMethodSeparately() async throws {
        let server = InMemoryCloudKitServer()
        let log = CloudKitDriverCallLog()
        let counting = CountingCloudKitDriver(inner: device(server, providing: []), log: log)
        _ = try await counting.currentAccountIdentity()
        try await counting.ensureZone()
        try await counting.ensureZone(zone)
        try await counting.fetchChanges(zoneIDs: [zone])
        _ = try await counting.fetchRecordsIfPresent([CKRecord.ID(recordName: "a", zoneID: zone)], desiredKeys: nil)
        let counts = log.snapshot
        XCTAssertEqual(counts[.currentAccountIdentity], 1)
        XCTAssertEqual(counts[.ensureZone], 1)
        XCTAssertEqual(counts[.ensureZoneID], 1)
        XCTAssertEqual(counts[.fetchChangesInZones], 1)
        XCTAssertEqual(counts[.fetchChanges], 0)
        XCTAssertEqual(counts[.fetchRecordsIfPresent], 1)
        XCTAssertEqual(counts.records(for: .fetchRecordsIfPresent), 0, "an absent record is not counted as returned")
        XCTAssertEqual(counts.totalCalls, 5)
    }

    func testTheCountingDriverKeepsEachCallsRequestedAndReturnedRecordsEvenWhenItThrows() async throws {
        let server = InMemoryCloudKitServer()
        let log = CloudKitDriverCallLog()
        let counting = CountingCloudKitDriver(inner: device(server, providing: []), log: log)
        let present = record("present", "p")
        _ = try await send([present], atomic: false, via: device(server, providing: [present]))
        func id(_ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name, zoneID: zone) }

        let hit = try await counting.fetchRecordsIfPresent([id("present"), id("absent")], desiredKeys: nil)
        XCTAssertEqual(hit.count, 1)
        _ = try await counting.fetchRecordsIfPresent([id("absent")], desiredKeys: nil)
        await server.scriptRateLimit(retryAfterSeconds: 3)
        do {
            _ = try await counting.fetchRecordsIfPresent([id("present"), id("a"), id("b")], desiredKeys: nil)
            XCTFail("expected the scripted rate limit")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .requestRateLimited)
        }
        _ = try await counting.fetchRecords([id("present")])
        await counting.addPendingRecordZoneChanges([.saveRecord(id("present")), .saveRecord(id("x"))])
        try await counting.sendChanges()
        try await counting.sendChanges()

        let counts = log.snapshot
        XCTAssertEqual(counts.requested(for: .fetchRecordsIfPresent), [2, 1, 3], "ids asked for, whatever came back")
        XCTAssertEqual(counts.returned(for: .fetchRecordsIfPresent), [1, 0, nil], "the thrown call returned nothing")
        XCTAssertEqual(counts.entries.filter { $0.method == .fetchRecordsIfPresent }.map(\.threw), [false, false, true])
        XCTAssertEqual(counts[.fetchRecordsIfPresent], 3, "a call that throws still counts")
        XCTAssertEqual(counts.records(for: .fetchRecordsIfPresent), 1, "the aggregate is returned records only")
        XCTAssertEqual(counts.requested(for: .fetchRecords), [1])
        XCTAssertEqual(counts.returned(for: .fetchRecords), [1])
        XCTAssertEqual(counts.requested(for: .sendChanges), [2, 0], "a flush carries the pending changes, an empty one none")
        XCTAssertEqual(counts.recordCalls.map(\.description), [
            "fetchRecordsIfPresent(requested 2, returned 1)",
            "fetchRecordsIfPresent(requested 1, returned 0)",
            "fetchRecordsIfPresent(requested 3, threw)",
            "fetchRecords(requested 1, returned 1)",
            "addPendingRecordZoneChanges(requested 2)",
            "sendChanges(requested 2)",
        ])

        let later = log.snapshot
        _ = try await counting.fetchRecordsIfPresent([id("present")], desiredKeys: nil)
        XCTAssertEqual(log.snapshot.since(later).entries.map(\.description), ["fetchRecordsIfPresent(requested 1, returned 1)"])
    }
}
