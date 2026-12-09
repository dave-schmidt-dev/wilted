import CloudKit
import WiltedCloudKit
import WiltedCloudKitTestSupport
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// The canonical owner-bound command round after batching, counted where the driver sees it.
///
/// Driver operations are not network requests, because CKSyncEngine may split or merge them, and live
/// traffic is unmeasured. The constants below are what this fixture measured by running the round
/// after batched command delivery, each paired with the Task 1.1 baseline in
/// `CommandRoundCharacterizationTests` so a failure shows both numbers. A change that adds or removes
/// driver operations must move them on purpose.
final class CommandDeliveryFullRoundTests: XCTestCase {
    private static let write = ["addPendingRecordZoneChanges(requested 1)", "sendChanges(requested 1)"]
    private static func batch(_ n: Int) -> [String] {
        ["addPendingRecordZoneChanges(requested \(n))", "sendChanges(requested \(n))"]
    }
    private static func fetch(_ requested: Int, _ returned: Int) -> String {
        "fetchRecordsIfPresent(requested \(requested), returned \(returned))"
    }

    private static func converted(_ observation: DeviceObservation) -> CommandRoundDeviceObservation {
        CommandRoundDeviceObservation(driver: observation.driver, app: observation.app, recordCalls: observation.recordCalls)
    }

    /// Task 1.1 baseline, measured at 5f57223d before batching: one send, one publish and one lookup per record.
    static let baselineRound = CommandRoundObservation(
        phone: converted(CommandRoundCharacterizationTests.measuredRound.phone),
        mac: converted(CommandRoundCharacterizationTests.measuredRound.mac))
    static let baselineReplay = CommandRoundObservation(
        phone: converted(CommandRoundCharacterizationTests.measuredReplay.phone),
        mac: converted(CommandRoundCharacterizationTests.measuredReplay.mac))

    private static let roundDriver = CloudKitDriverCounts(
        calls: [.currentAccountIdentity: 1, .ensureZone: 1, .fetchRecordsIfPresent: 3,
                .sendChanges: 2, .addPendingRecordZoneChanges: 2],
        records: [.fetchRecordsIfPresent: 4, .sendChanges: 4, .addPendingRecordZoneChanges: 4])

    // measured by running the round after batching (Task 2.2): one owner lookup and one zone check per
    // device, one records request and one index request each way, and the Mac reads every index it has
    // no copy of in the same request as the records it has not seen.
    static let measuredRound = CommandRoundObservation(
        phone: CommandRoundDeviceObservation(
            driver: roundDriver,
            app: LibraryTransportCallCounts(calls: ["send(intents)": 1, "intentOutcomes": 1]),
            recordCalls: batch(3) + [fetch(1, 0)] + batch(1) + [fetch(1, 1), fetch(3, 3)]),
        mac: CommandRoundDeviceObservation(
            driver: roundDriver,
            app: LibraryTransportCallCounts(calls: ["poll": 1, "publishIntentOutcomes": 1]),
            recordCalls: [fetch(2, 1), fetch(3, 3), fetch(4, 0)] + batch(3) + batch(1)))

    // measured: the replay finds every record and index already confirmed, so only the two app calls remain.
    static let measuredReplay = CommandRoundObservation(
        phone: CommandRoundDeviceObservation(driver: CloudKitDriverCounts(),
                                             app: LibraryTransportCallCounts(calls: ["send(intents)": 1])),
        mac: CommandRoundDeviceObservation(driver: CloudKitDriverCounts(),
                                           app: LibraryTransportCallCounts(calls: ["publishIntentOutcomes": 1])))

    private func assertSucceeded(_ results: [String: Result<Void, Error>], _ ids: [String], _ message: String) {
        XCTAssertEqual(Set(results.keys), Set(ids), message)
        for (id, result) in results { XCTAssertNoThrow(try result.get(), "\(message) \(id)") }
    }

    func testTheFullRoundAndItsReplayKeepTheirMeasuredCosts() async throws {
        let scenario = try await CommandRoundScenario()
        let ids = scenario.intents.map(\.id)
        var results: CommandRoundScenario.RoundResults?
        let round = try await scenario.phase { results = try await scenario.runRound() }
        let storedOutcomes = await scenario.allRecords(ofType: .outcome)
        var replayResults: CommandRoundScenario.RoundResults?
        let replay = try await scenario.phase { replayResults = try await scenario.runReplay() }
        let afterReplay = await scenario.allRecords(ofType: .outcome)

        let report = """
            round observed:\(round)
            round expected:\(Self.measuredRound)
            round baseline (Task 1.1, before batching):\(Self.baselineRound)
            replay observed:\(replay)
            replay expected:\(Self.measuredReplay)
            replay baseline (Task 1.1, before batching):\(Self.baselineReplay)
            """
        XCTAssertEqual(results?.polled, Set(ids), "the Mac read all three decisions")
        assertSucceeded(results?.sent ?? [:], ids, "send")
        assertSucceeded(results?.published ?? [:], ids, "publish")
        XCTAssertEqual(results?.outcomesRead.map(\.intentID).sorted(), ids.sorted(), "the phone read all three outcomes")
        XCTAssertEqual(storedOutcomes.count, 3)
        XCTAssertEqual(round, Self.measuredRound, report)
        XCTAssertEqual(replay, Self.measuredReplay, report)
        XCTAssertEqual(replay.phone.driver[.sendChanges], 0, "the replayed intents are not sent again")
        XCTAssertEqual(replay.mac.driver[.sendChanges], 0, "the replayed outcomes are not written again")
        XCTAssertEqual(afterReplay.map(\.recordID), storedOutcomes.map(\.recordID))
        XCTAssertEqual(afterReplay.map(\.recordChangeTag), storedOutcomes.map(\.recordChangeTag), "no outcome was rewritten")
        assertSucceeded(replayResults?.sent ?? [:], ids, "replay send")
    }

    func testTheMeasuredRoundNeverCostsMoreThanTheBaseline() {
        for (now, before) in [(Self.measuredRound.phone, Self.baselineRound.phone), (Self.measuredRound.mac, Self.baselineRound.mac),
                              (Self.measuredReplay.phone, Self.baselineReplay.phone)] {
            for method in CloudKitDriverMethod.allCases {
                XCTAssertLessThanOrEqual(now.driver[method], before.driver[method], "\(method)")
            }
        }
    }

    // MARK: - Account switch during the outcome publish

    private let mapper = LibraryRecordMapper()

    private func outcomeIndexIDs(_ scenario: CommandRoundScenario) async throws -> [String]? {
        guard let record = await scenario.server.record(for: try mapper.recordID(outcomeIndexFor: "phone")),
              case let .outcomeIndex(index)? = try? mapper.decode(record) else { return nil }
        return index.intentIDs
    }

    private func assertAccountChanged(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        guard case CloudKitSyncError.accountChanged = error else {
            return XCTFail("expected accountChanged, got \(error)", file: file, line: line)
        }
    }

    func testAnAccountSwitchWhileTheStoredOutcomesAreBeingReadCommitsNothingUnderTheNewOwner() async throws {
        let scenario = try await CommandRoundScenario()
        _ = try await scenario.phoneSendsDecisions()
        _ = try await scenario.macPolls()
        let first = try mapper.recordID(outcome: try scenario.outcomes()[0]).recordName
        await scenario.server.scriptRecordFailure(recordName: first, code: .constraintViolation,
                                                  beforeFailing: scenario.switchOwnerAction(for: scenario.mac))
        let before = scenario.mac.driverLog.snapshot
        do {
            _ = try await scenario.macPublishesOutcomes()
            XCTFail("expected the account change")
        } catch { assertAccountChanged(error) }
        // measured: a cold writer reads the stored outcomes before it writes, and the switch lands in that
        // read, so the Mac makes no write request at all.
        XCTAssertEqual(scenario.mac.driverLog.snapshot.since(before)[.sendChanges], 0, "no write request was made")
        let outcomeRecords = await scenario.allRecords(ofType: .outcome)
        let indexRecords = await scenario.allRecords(ofType: .outcomeIndex)
        XCTAssertTrue(outcomeRecords.isEmpty, "no outcome exists under either account")
        XCTAssertTrue(indexRecords.isEmpty, "no outcome index exists under either account")
        await scenario.server.switchOwner(to: InMemoryCloudKitServer.defaultOwnerToken, notifyDrivers: false)
    }

    func testAnAccountSwitchDuringTheOutcomeIndexConflictRetryCommitsNothingFurther() async throws {
        let scenario = try await CommandRoundScenario()
        let outcomes = try scenario.outcomes()
        // The first publish warms this writer's caches, so the scripted conflict meets the index save.
        _ = try await scenario.mac.counted.publishIntentOutcomes([outcomes[0]])
        await scenario.server.scriptRecordFailure(
            recordName: try mapper.recordID(outcomeIndexFor: "phone").recordName, code: .serverRecordChanged,
            beforeFailing: scenario.switchOwnerAction(for: scenario.mac))
        let before = scenario.mac.driverLog.snapshot
        do {
            _ = try await scenario.mac.counted.publishIntentOutcomes(Array(outcomes.dropFirst()))
            XCTFail("expected the account change")
        } catch { assertAccountChanged(error) }
        XCTAssertEqual(scenario.mac.driverLog.snapshot.since(before).calls[.sendChanges], 2, "records and one index attempt, no retry")
        await scenario.server.switchOwner(to: InMemoryCloudKitServer.defaultOwnerToken, notifyDrivers: false)
        let ids = try await outcomeIndexIDs(scenario)
        XCTAssertEqual(ids, [outcomes[0].intentID], "the retry never reached the server")
    }

    // MARK: - Rate limit

    func testARateLimitMakesNoDriverWriteBeforeTheRetryAfterWait() async throws {
        let scenario = try await CommandRoundScenario()
        await scenario.server.scriptRateLimit(retryAfterSeconds: 30)
        do {
            _ = try await scenario.macPublishesOutcomes()
            XCTFail("expected the rate limit")
        } catch { XCTAssertNil(error as? TransportThrottled, "the first call reaches the server") }
        let stored = await scenario.allRecords(ofType: .outcome)
        XCTAssertTrue(stored.isEmpty, "nothing was written")

        let before = scenario.mac.driverLog.snapshot
        do {
            _ = try await scenario.macPublishesOutcomes()
            XCTFail("expected the gate to refuse")
        } catch let throttled as TransportThrottled {
            XCTAssertEqual(throttled.retryAt, Date(timeIntervalSince1970: 2_030))
        }
        let waiting = scenario.mac.driverLog.snapshot.since(before)
        XCTAssertEqual(waiting.totalCalls, 0, "no driver call of any kind before the wait is over: \(waiting)")

        scenario.clock.advance(31)
        let published = try await scenario.macPublishesOutcomes()
        assertSucceeded(published, scenario.intents.map(\.id), "publish after the wait")
        let after = await scenario.allRecords(ofType: .outcome)
        XCTAssertEqual(after.count, 3)
    }
}
