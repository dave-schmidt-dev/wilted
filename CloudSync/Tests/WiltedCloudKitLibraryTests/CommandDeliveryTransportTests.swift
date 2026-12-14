import CloudKit
import WiltedCloudKit
import WiltedCloudKitTestSupport
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// One writer for command records: records first, then the index naming only what was saved,
/// first results kept, and every request fenced to the account it began under.
final class CommandDeliveryTransportTests: XCTestCase {
    private let mapper = LibraryRecordMapper()
    private let created = Date(timeIntervalSince1970: 1_000)

    private func intents(_ count: Int = 3) throws -> [LibraryIntent] {
        try (1...count).map { try .keep(entryID: item("ep-\($0)"), deviceID: "phone", createdAt: created, id: "d-\($0)") }
    }

    private func name(_ intent: LibraryIntent) throws -> String { try mapper.recordID(intent: intent).recordName }

    private func devices() async throws -> (server: InMemoryCloudKitServer, phone: CommandRoundDevice, mac: CommandRoundDevice) {
        let server = InMemoryCloudKitServer()
        let clock = CommandRoundClock(Date(timeIntervalSince1970: 2_000))
        let phone = try CommandRoundDevice(deviceID: "phone", writer: false, server: server, clock: clock)
        let mac = try CommandRoundDevice(deviceID: "mac", writer: true, server: server, clock: clock)
        try await phone.start()
        try await mac.start()
        return (server, phone, mac)
    }

    private func intentIndexIDs(_ server: InMemoryCloudKitServer) async throws -> [String]? {
        guard let record = await server.record(for: try mapper.recordID(intentIndexFor: "phone")),
              case let .intentIndex(index)? = try? mapper.decode(record) else { return nil }
        return index.intentIDs
    }

    private func outcomeIndexIDs(_ server: InMemoryCloudKitServer) async throws -> [String]? {
        guard let record = await server.record(for: try mapper.recordID(outcomeIndexFor: "phone")),
              case let .outcomeIndex(index)? = try? mapper.decode(record) else { return nil }
        return index.intentIDs
    }

    private func storedOutcome(_ server: InMemoryCloudKitServer, _ outcome: IntentOutcome) async throws -> IntentOutcome? {
        guard let record = await server.record(for: try mapper.recordID(outcome: outcome)),
              case let .outcome(stored)? = try? mapper.decode(record) else { return nil }
        return stored
    }

    // MARK: - Joining and batching

    func testTwoConcurrentIdenticalSendsSaveTheIntentOnce() async throws {
        let (server, phone, _) = try await devices()
        let intent = try intents(1)[0]
        async let first: Void = phone.throttled.send(intent: intent)
        async let second: Void = phone.throttled.send(intent: intent)
        _ = try await (first, second)
        let counts = phone.driverLog.snapshot
        XCTAssertEqual(counts.requested(for: .addPendingRecordZoneChanges), [1, 1], "one intent save, one index save")
        XCTAssertEqual(counts.calls[.sendChanges], 2)
        let stored = await server.records().filter { $0.recordType == LibraryRecordType.intent.rawValue }
        XCTAssertEqual(stored.count, 1)
    }

    func testThreeIntentsTakeOneRecordsRequestOneIndexRequestAndOneAccountLookup() async throws {
        let (server, phone, _) = try await devices()
        let before = phone.driverLog.snapshot
        let results = try await phone.throttled.send(intents: try intents())
        let delta = phone.driverLog.snapshot.since(before)
        XCTAssertEqual(results.count, 3)
        for (id, result) in results { XCTAssertNoThrow(try result.get(), id) }
        XCTAssertEqual(delta.requested(for: .addPendingRecordZoneChanges), [3, 1])
        XCTAssertEqual(delta.calls[.sendChanges], 2)
        XCTAssertEqual(delta.calls[.currentAccountIdentity], 1)
        let ids = try await intentIndexIDs(server)
        XCTAssertEqual(ids, ["d-1", "d-2", "d-3"])
    }

    func testAFailedIntentRecordIsReportedAloneAndLeftOutOfTheIndex() async throws {
        let (server, phone, _) = try await devices()
        let batch = try intents()
        await server.scriptRecordFailure(recordName: try name(batch[1]), code: .constraintViolation)
        let results = try await phone.throttled.send(intents: batch)
        XCTAssertNoThrow(try results["d-1"]?.get())
        XCTAssertNoThrow(try results["d-3"]?.get())
        XCTAssertThrowsError(try results["d-2"]?.get())
        let ids = try await intentIndexIDs(server)
        XCTAssertEqual(ids, ["d-1", "d-3"], "the index never names a record that was not saved")
    }

    // MARK: - Immutable first results

    func testPublishingOverADifferentStoredOutcomeKeepsTheFirstOne() async throws {
        let (server, _, mac) = try await devices()
        let intent = try intents(1)[0]
        let first = try IntentOutcome.applied(for: intent, at: created)
        let second = try IntentOutcome.rejected(for: intent, reason: IntentOutcome.reasonExpired, at: created)
        let other = try CommandRoundDevice(
            deviceID: "mac", writer: true, server: server,
            clock: CommandRoundClock(Date(timeIntervalSince1970: 2_000)))
        try await other.start()
        _ = try await other.throttled.publishIntentOutcomes([first])

        // A cold cache fetches the stored outcome first, so no write is attempted at all.
        let cold = try await mac.transport.publishOutcomesKeepingFirst([second])
        XCTAssertEqual(try cold[intent.id]?.get(), first)
        var stored = try await storedOutcome(server, first)
        XCTAssertEqual(stored, first)

        // A warm cache holding a different outcome refuses the write without a request.
        let before = mac.driverLog.snapshot
        let warm = try await mac.transport.publishOutcomesKeepingFirst([second])
        XCTAssertEqual(try warm[intent.id]?.get(), first)
        XCTAssertEqual(mac.driverLog.snapshot.since(before).calls[.sendChanges] ?? 0, 0)
        stored = try await storedOutcome(server, first)
        XCTAssertEqual(stored, first)
    }

    func testAConflictingIntentKeepsTheServersCopyAndANewOneIsNeverWrittenOver() async throws {
        let (server, phone, _) = try await devices()
        let mine = try LibraryIntent.keep(entryID: item("ep-1"), deviceID: "phone", createdAt: created, id: "d-1")
        let theirs = try LibraryIntent.skip(entryID: item("ep-1"), deviceID: "phone", createdAt: created, id: "d-1")
        // The other writer's copy lands after this writer's save was prepared and before the server saw it.
        let other = try CommandRoundDevice(
            deviceID: "phone", writer: false, server: server,
            clock: CommandRoundClock(Date(timeIntervalSince1970: 2_000)))
        try await other.start()
        await server.scriptRecordFailure(recordName: try name(mine), code: .serverRecordChanged) {
            _ = try? await other.throttled.send(intents: [theirs])
        }
        let results = try await phone.throttled.send(intents: [mine])
        XCTAssertNoThrow(try results["d-1"]?.get(), "a copy already stored counts as delivered")
        let record = await server.record(for: try mapper.recordID(intent: mine))
        let stored = record.flatMap { try? mapper.decode($0) }
        XCTAssertEqual(stored, .intent(theirs), "the server's copy was not overwritten")
    }

    // MARK: - Index repair

    func testAnIndexFailureIsRepairedByTheNextPublishEvenAfterAScan() async throws {
        let (server, _, mac) = try await devices()
        let batch = try intents(2)
        let warm = try IntentOutcome.applied(for: batch[1], at: created)
        let outcome = try IntentOutcome.applied(for: batch[0], at: created)
        _ = try await mac.throttled.publishIntentOutcomes([warm])
        await server.scriptRecordFailure(recordName: try mapper.recordID(outcomeIndexFor: "phone").recordName,
                                         code: .constraintViolation)
        let failed = try await mac.throttled.publishIntentOutcomes([outcome])
        XCTAssertThrowsError(try failed[outcome.intentID]?.get())
        let unrepaired = try await outcomeIndexIDs(server)
        XCTAssertEqual(unrepaired, [warm.intentID], "the saved record is not in the index yet")
        // A scan reads the record and the index; it must not count the id as confirmed.
        _ = try await mac.transport.intentOutcomes()
        let retried = try await mac.throttled.publishIntentOutcomes([outcome])
        XCTAssertNoThrow(try retried[outcome.intentID]?.get())
        let repaired = try await outcomeIndexIDs(server)
        XCTAssertEqual(repaired, [outcome.intentID, warm.intentID].sorted())
    }

    func testAZoneResetMakesAReplayWriteTheRecordsAndTheIndexAgain() async throws {
        let (server, phone, _) = try await devices()
        let batch = try intents()
        _ = try await phone.throttled.send(intents: batch)
        let first = try await phone.transport.fetchChanges(since: nil)
        await server.resetZone()
        _ = try? await phone.transport.fetchChanges(since: first.token)
        let replay = try await phone.throttled.send(intents: batch)
        for (id, result) in replay { XCTAssertNoThrow(try result.get(), id) }
        let intentRecords = await server.records().filter { $0.recordType == LibraryRecordType.intent.rawValue }
        XCTAssertEqual(intentRecords.count, 3)
        let ids = try await intentIndexIDs(server)
        XCTAssertEqual(ids, ["d-1", "d-2", "d-3"])
    }

    func testAResetDuringTheStoredOutcomeReadDoesNotRepopulateTheCachesFromTheOldZone() async throws {
        let (server, _, mac) = try await devices()
        let intent = try intents(1)[0]
        let outcome = try IntentOutcome.applied(for: intent, at: created)
        _ = try await mac.throttled.publishIntentOutcomes([outcome])
        // Cold caches, so the next publish reads the stored outcome first; the zone is reset mid-read.
        let transport = mac.transport
        await transport.clearRecordCache()
        await transport.clearCommandState()
        await server.holdNextFetch {
            await server.resetZone()
            await transport.clearRecordCache()
            await transport.clearCommandState()
        }
        let held = try? await mac.throttled.publishIntentOutcomes([outcome])
        XCTAssertNil(held?[outcome.intentID], "the held request is superseded, not answered from the old zone")
        let cached = await transport.outcomeCache
        XCTAssertTrue(cached.isEmpty, "the old zone's outcome was not cached")
        let replay = try await mac.throttled.publishIntentOutcomes([outcome])
        for (id, result) in replay { XCTAssertNoThrow(try result.get(), id) }
        let stored = try await storedOutcome(server, outcome)
        XCTAssertNotNil(stored, "the replay saved the record in the new zone")
        let ids = try await outcomeIndexIDs(server)
        XCTAssertEqual(ids, [outcome.intentID], "and the index names a record that exists")
    }

    // MARK: - Account fence

    /// Switches the owner from inside the server request and waits until the transport has noticed.
    private func switchOwner(_ server: InMemoryCloudKitServer, _ transport: CloudKitLibraryTransport) -> @Sendable () async -> Void {
        {
            await server.switchOwner(to: "sha256:another-account")
            for _ in 0..<500 where await !transport.isQuarantined() { try? await Task.sleep(nanoseconds: 2_000_000) }
        }
    }

    private func assertAccountChanged(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case CloudKitSyncError.accountChanged = error else {
            return XCTFail("expected accountChanged, got \(error)", file: file, line: line)
        }
    }

    func testAnOwnerSwitchBetweenTheRecordsAndTheIndexRequestsCommitsNothingFurther() async throws {
        let (server, phone, _) = try await devices()
        let batch = try intents()
        await server.scriptRecordFailure(recordName: try name(batch[0]), code: .constraintViolation,
                                         beforeFailing: switchOwner(server, phone.transport))
        let before = phone.driverLog.snapshot
        do {
            _ = try await phone.throttled.send(intents: batch)
            XCTFail("expected the account change")
        } catch { assertAccountChanged(error) }
        XCTAssertEqual(phone.driverLog.snapshot.since(before).calls[.sendChanges], 1, "the index request was never made")
        await server.switchOwner(to: InMemoryCloudKitServer.defaultOwnerToken, notifyDrivers: false)
        let index = try await intentIndexIDs(server)
        XCTAssertNil(index)
        let anywhere = await server.allRecords().filter { $0.recordType == LibraryRecordType.intentIndex.rawValue }
        XCTAssertTrue(anywhere.isEmpty, "no index record exists under either account")
    }

    func testAnOwnerSwitchDuringTheOutcomeIndexConflictRetryCommitsNothingFurther() async throws {
        let (server, _, mac) = try await devices()
        let batch = try intents()
        // The first publish warms this writer's caches, so the scripted conflict meets the index save.
        _ = try await mac.throttled.publishIntentOutcomes([try .applied(for: batch[0], at: created)])
        await server.scriptRecordFailure(recordName: try mapper.recordID(outcomeIndexFor: "phone").recordName,
                                         code: .serverRecordChanged, beforeFailing: switchOwner(server, mac.transport))
        let before = mac.driverLog.snapshot
        do {
            _ = try await mac.throttled.publishIntentOutcomes([try .applied(for: batch[1], at: created)])
            XCTFail("expected the account change")
        } catch { assertAccountChanged(error) }
        XCTAssertEqual(mac.driverLog.snapshot.since(before).calls[.sendChanges], 2, "records and one index attempt, no retry")
        await server.switchOwner(to: InMemoryCloudKitServer.defaultOwnerToken, notifyDrivers: false)
        let ids = try await outcomeIndexIDs(server)
        XCTAssertEqual(ids, [batch[0].id], "the retry never reached the server")
    }

    // MARK: - Pressure

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var now = Date(timeIntervalSince1970: 2_000)
        var date: Date { lock.withLock { now } }
        func advance(_ seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
    }

    func testARateLimitLeavesTheBatchUnsentAndTheGateRejectsUntilRetryAfter() async throws {
        let (server, phone, _) = try await devices()
        let clock = Clock()
        let gate = TransportGate(clock: { clock.date }, jitter: { _ in 0 })
        let throttled = ThrottledLibraryTransport(wrapping: phone.transport, gate: gate)
        await server.scriptRateLimit(retryAfterSeconds: 30)
        let batch = try intents()
        do {
            _ = try await throttled.send(intents: batch)
            XCTFail("expected the rate limit")
        } catch { XCTAssertNil(error as? TransportThrottled, "the first call reaches the server") }
        let stored = await server.records().filter { $0.recordType == LibraryRecordType.intent.rawValue }
        XCTAssertTrue(stored.isEmpty, "nothing was sent")
        let index = try await intentIndexIDs(server)
        XCTAssertNil(index)

        let before = phone.driverLog.snapshot
        do {
            _ = try await throttled.send(intents: batch)
            XCTFail("expected the gate to refuse")
        } catch let throttled as TransportThrottled {
            XCTAssertEqual(throttled.retryAt, Date(timeIntervalSince1970: 2_030))
        }
        XCTAssertEqual(phone.driverLog.snapshot.since(before).totalCalls, 0, "the gate stopped it before any request")

        clock.advance(31)
        let results = try await throttled.send(intents: batch)
        for (id, result) in results { XCTAssertNoThrow(try result.get(), id) }
    }
}
