import CloudKit
import WiltedCloudKit
import WiltedCloudKitTestSupport
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// What one device's driver and app-facing transport counted over one phase of the round.
struct DeviceObservation: Equatable, CustomStringConvertible {
    var driver: CloudKitDriverCounts
    var app: LibraryTransportCallCounts
    /// The driver calls that carried or returned records, each with its own requested and returned
    /// counts, in order. `driver` equality compares per-method aggregates only.
    var recordCalls: [String] = []

    /// `driver` already prints its per-call entries, so `recordCalls` is not printed again.
    var description: String { "driver[\(driver)] app[\(app)]" }
}

/// Both devices over one phase.
struct RoundObservation: Equatable, CustomStringConvertible {
    var phone: DeviceObservation
    var mac: DeviceObservation

    var description: String { "\n  phone: \(phone)\n  mac:   \(mac)" }
}

/// One device wired the way the app wires it: counting(throttled(cloudKit)). A real
/// `CloudKitLibraryTransport` over an in-memory driver, wrapped in the `ThrottledLibraryTransport`
/// the app puts around it, with the counter outside so it counts what the app asked for. The gate
/// uses a fixed clock and no jitter, so it never waits and the run is deterministic.
struct CountedDevice {
    let transport: CloudKitLibraryTransport
    let throttled: ThrottledLibraryTransport
    let counted: CountingLibraryTransport
    let driverLog: CloudKitDriverCallLog

    init(deviceID: String, writer: Bool, server: InMemoryCloudKitServer) throws {
        let outbox = CloudKitLibraryOutbox()
        let log = CloudKitDriverCallLog()
        let zone = LibraryRecordMapper().zoneID
        let factory: CloudKitEngineDriverFactory = { state in
            CountingCloudKitDriver(
                inner: InMemoryCloudKitDriver(server: server, zoneID: zone, stateData: state,
                                              recordProvider: { outbox.record(for: $0) }),
                log: log)
        }
        transport = try CloudKitLibraryTransport(
            deviceID: deviceID, isLibraryWriter: writer, driver: try factory(nil), driverFactory: factory, outbox: outbox,
            knownOwnerToken: InMemoryCloudKitServer.defaultOwnerToken)
        throttled = ThrottledLibraryTransport(
            wrapping: transport, gate: TransportGate(clock: { Date(timeIntervalSince1970: 2_000) }, jitter: { _ in 0 }))
        counted = CountingLibraryTransport(throttled)
        driverLog = log
    }

    /// The launch check the app makes before any write: it learns the signed-in owner. Not part of a round.
    /// It also waits for the transport's event subscription, which starts in its own task, so that call
    /// lands before a round is counted rather than inside it.
    func start() async throws {
        try await counted.verifyOwner()
        guard await driverLog.waitForCalls(.events) else { throw CloudKitDriverStartupTimeout(method: .events) }
    }

    var observation: DeviceObservation { DeviceObservation(driver: driverLog.snapshot, app: counted.snapshot) }
}

/// The canonical command round, counted where the driver sees it: a phone and a Mac, each a real
/// `CloudKitLibraryTransport`, share one owner and one in-memory server. The phone sends three
/// decision intents, the Mac polls and publishes three outcomes, the phone reads them, then the
/// phone sends the same three intents again (a replay after a lost acknowledgement).
///
/// Driver operations are not network requests, because CKSyncEngine may split or merge them, and
/// live traffic is unmeasured. The counts below are what this fixture measured, pinned so a later
/// change that adds or removes driver operations must move them on purpose. `measuredRound` and
/// `measuredReplay` are the baseline from before command delivery was batched; the `...AfterBatching`
/// counts were measured after it, and the baseline is kept so the saving stays visible.
final class CommandRoundCharacterizationTests: XCTestCase {
    private let created = Date(timeIntervalSince1970: 1_000)

    private static let queue = "addPendingRecordZoneChanges(requested 1)"
    private static let flush = "sendChanges(requested 1)"
    /// One intent or outcome written: it is queued, then flushed.
    private static let write = [queue, flush]
    private static func batch(_ n: Int) -> [String] {
        ["addPendingRecordZoneChanges(requested \(n))", "sendChanges(requested \(n))"]
    }
    private static func fetch(_ requested: Int, _ returned: Int) -> String {
        "fetchRecordsIfPresent(requested \(requested), returned \(returned))"
    }

    // measured at 5f57223d (baseline before batching: one owner lookup and one zone check per save)
    static let measuredRound = RoundObservation(
        phone: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 6, .ensureZone: 6, .fetchRecordsIfPresent: 3,
                        .sendChanges: 6, .addPendingRecordZoneChanges: 6],
                records: [.fetchRecordsIfPresent: 4, .sendChanges: 6, .addPendingRecordZoneChanges: 6]),
            app: LibraryTransportCallCounts(calls: ["send(intent)": 3, "intentOutcomes": 1]),
            recordCalls: write + [fetch(1, 0)] + Array([write, write, write, write, write].joined()) + [fetch(1, 1), fetch(3, 3)]),
        mac: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 6, .ensureZone: 6, .fetchRecordsIfPresent: 5,
                        .sendChanges: 6, .addPendingRecordZoneChanges: 6],
                records: [.fetchRecordsIfPresent: 4, .sendChanges: 6, .addPendingRecordZoneChanges: 6]),
            app: LibraryTransportCallCounts(calls: ["poll": 1, "publishIntentOutcome": 3]),
            recordCalls: [fetch(2, 1), fetch(3, 3), fetch(1, 0)] + write + write
                + [fetch(1, 0)] + write + write + [fetch(1, 0)] + write + write))

    // measured at 5f57223d (baseline before batching: the replay saved every record again)
    static let measuredReplay = RoundObservation(
        phone: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 6, .ensureZone: 6, .sendChanges: 6, .addPendingRecordZoneChanges: 6],
                records: [.sendChanges: 6, .addPendingRecordZoneChanges: 6]),
            app: LibraryTransportCallCounts(calls: ["send(intent)": 3]),
            recordCalls: Array([write, write, write, write, write, write].joined())),
        mac: DeviceObservation(driver: CloudKitDriverCounts(calls: [:]), app: LibraryTransportCallCounts(calls: [:])))

    // measured after batching, the same three single calls each way: a call takes one owner lookup and one
    // zone check for its record and its index together, the Mac reads the index it has no copy of in the same
    // request as the outcome it has not seen, and the replay finds every record and index already confirmed.
    static let measuredRoundAfterBatching = RoundObservation(
        phone: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 3, .ensureZone: 3, .fetchRecordsIfPresent: 3,
                        .sendChanges: 6, .addPendingRecordZoneChanges: 6],
                records: [.fetchRecordsIfPresent: 4, .sendChanges: 6, .addPendingRecordZoneChanges: 6]),
            app: LibraryTransportCallCounts(calls: ["send(intent)": 3, "intentOutcomes": 1]),
            recordCalls: write + [fetch(1, 0)] + Array([write, write, write, write, write].joined()) + [fetch(1, 1), fetch(3, 3)]),
        mac: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 3, .ensureZone: 3, .fetchRecordsIfPresent: 5,
                        .sendChanges: 6, .addPendingRecordZoneChanges: 6],
                records: [.fetchRecordsIfPresent: 4, .sendChanges: 6, .addPendingRecordZoneChanges: 6]),
            app: LibraryTransportCallCounts(calls: ["poll": 1, "publishIntentOutcome": 3]),
            recordCalls: [fetch(2, 1), fetch(3, 3), fetch(2, 0)] + write + write
                + [fetch(1, 0)] + write + write + [fetch(1, 0)] + write + write))

    static let measuredReplayAfterBatching = RoundObservation(
        phone: DeviceObservation(driver: CloudKitDriverCounts(calls: [:]),
                                 app: LibraryTransportCallCounts(calls: ["send(intent)": 3])),
        mac: DeviceObservation(driver: CloudKitDriverCounts(calls: [:]), app: LibraryTransportCallCounts(calls: [:])))

    private func decisions() throws -> [LibraryIntent] {
        [
            try .keep(entryID: item("ep-1"), deviceID: "phone", createdAt: created, id: "d-1"),
            try .skip(entryID: item("ep-2"), deviceID: "phone", createdAt: created, id: "d-2"),
            try .markDone(entryID: item("ep-3"), deviceID: "phone", createdAt: created, id: "d-3"),
        ]
    }

    /// Runs `body` and returns what each device's driver and app calls did during it.
    private func phase(_ phone: CountedDevice, _ mac: CountedDevice, _ body: () async throws -> Void) async throws -> RoundObservation {
        let before = (phone: phone.observation, mac: mac.observation)
        try await body()
        let after = (phone: phone.observation, mac: mac.observation)
        func delta(_ before: DeviceObservation, _ after: DeviceObservation) -> DeviceObservation {
            let driver = after.driver.since(before.driver)
            return DeviceObservation(driver: driver, app: after.app.since(before.app),
                                     recordCalls: driver.recordCalls.map(\.description))
        }
        return RoundObservation(phone: delta(before.phone, after.phone), mac: delta(before.mac, after.mac))
    }

    private func devices() async throws -> (phone: CountedDevice, mac: CountedDevice) {
        let server = InMemoryCloudKitServer()
        let phone = try CountedDevice(deviceID: "phone", writer: false, server: server)
        let mac = try CountedDevice(deviceID: "mac", writer: true, server: server)
        try await phone.start()
        try await mac.start()
        await mac.counted.track(devices: ["phone"], entries: [])
        return (phone, mac)
    }

    func testPhoneDecisionsMacOutcomesAndTheReplayKeepTheirMeasuredCosts() async throws {
        let (phone, mac) = try await devices()
        let intents = try decisions()
        let round = try await phase(phone, mac) {
            for intent in intents { try await phone.counted.send(intent: intent) }
            let polled = try await mac.counted.poll([.intents])
            XCTAssertEqual(Set(polled.intents.map(\.id)), Set(intents.map(\.id)), "the Mac read all three decisions")
            for intent in intents { try await mac.counted.publishIntentOutcome(.applied(for: intent, at: created)) }
            let outcomes = try await phone.counted.intentOutcomes()
            XCTAssertEqual(outcomes.map(\.intentID).sorted(), intents.map(\.id).sorted(), "the phone read all three outcomes")
        }
        let replay = try await phase(phone, mac) {
            for intent in intents { try await phone.counted.send(intent: intent) }
        }

        let report = """
            command round observed:\(round)
            command round expected:\(Self.measuredRoundAfterBatching)
            replay observed:\(replay)
            replay expected:\(Self.measuredReplayAfterBatching)
            """
        XCTAssertEqual(round, Self.measuredRoundAfterBatching, report)
        XCTAssertEqual(replay, Self.measuredReplayAfterBatching, report)
    }

    func testBatchingNeverCostsMoreThanTheBaselineAndSavesOwnerLookupsAndReplays() {
        for (now, before) in [(Self.measuredRoundAfterBatching.phone, Self.measuredRound.phone),
                              (Self.measuredRoundAfterBatching.mac, Self.measuredRound.mac),
                              (Self.measuredReplayAfterBatching.phone, Self.measuredReplay.phone)] {
            for method in CloudKitDriverMethod.allCases { XCTAssertLessThanOrEqual(now.driver[method], before.driver[method], "\(method)") }
            XCTAssertLessThan(now.driver[.currentAccountIdentity], before.driver[.currentAccountIdentity])
        }
        XCTAssertEqual(Self.measuredReplayAfterBatching.phone.driver.totalCalls, 0)
    }

    // measured after batching, one batch each way: the same round as three calls, with the Mac's three outcomes
    // and the phone's three intents each going out as one records request and one index request.
    static let measuredBatchRound = RoundObservation(
        phone: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 1, .ensureZone: 1, .fetchRecordsIfPresent: 3,
                        .sendChanges: 2, .addPendingRecordZoneChanges: 2],
                records: [.fetchRecordsIfPresent: 4, .sendChanges: 4, .addPendingRecordZoneChanges: 4]),
            app: LibraryTransportCallCounts(calls: ["intentOutcomes": 1]),
            recordCalls: batch(3) + [fetch(1, 0)] + batch(1) + [fetch(1, 1), fetch(3, 3)]),
        mac: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 1, .ensureZone: 1, .fetchRecordsIfPresent: 3,
                        .sendChanges: 2, .addPendingRecordZoneChanges: 2],
                records: [.fetchRecordsIfPresent: 4, .sendChanges: 4, .addPendingRecordZoneChanges: 4]),
            app: LibraryTransportCallCounts(calls: ["poll": 1]),
            recordCalls: [fetch(2, 1), fetch(3, 3), fetch(4, 0)] + batch(3) + batch(1)))
    static let measuredBatchReplay = RoundObservation(
        phone: DeviceObservation(driver: CloudKitDriverCounts(calls: [:]), app: LibraryTransportCallCounts(calls: [:])),
        mac: DeviceObservation(driver: CloudKitDriverCounts(calls: [:]), app: LibraryTransportCallCounts(calls: [:])))

    /// `CountingLibraryTransport` has no batch methods yet, so a batch call goes to the throttled
    /// transport directly and is not in the app counts; the driver counts are what this test pins.
    func testOneBatchEachWayCostsOneRecordsRequestAndOneIndexRequest() async throws {
        let (phone, mac) = try await devices()
        let intents = try decisions()
        let round = try await phase(phone, mac) {
            let sent = try await phone.throttled.send(intents: intents)
            XCTAssertEqual(Set(sent.keys), Set(intents.map(\.id)))
            for (id, result) in sent { XCTAssertNoThrow(try result.get(), id) }
            let polled = try await mac.counted.poll([.intents])
            XCTAssertEqual(Set(polled.intents.map(\.id)), Set(intents.map(\.id)), "the Mac read all three decisions")
            let published = try await mac.throttled.publishIntentOutcomes(intents.map { try .applied(for: $0, at: created) })
            for (id, result) in published { XCTAssertNoThrow(try result.get(), id) }
            let outcomes = try await phone.counted.intentOutcomes()
            XCTAssertEqual(outcomes.map(\.intentID).sorted(), intents.map(\.id).sorted(), "the phone read all three outcomes")
        }
        let replay = try await phase(phone, mac) {
            let sent = try await phone.throttled.send(intents: intents)
            XCTAssertEqual(sent.count, 3)
        }
        let report = """
            batch round observed:\(round)
            batch round expected:\(Self.measuredBatchRound)
            batch replay observed:\(replay)
            batch replay expected:\(Self.measuredBatchReplay)
            """
        XCTAssertEqual(round, Self.measuredBatchRound, report)
        XCTAssertEqual(replay, Self.measuredBatchReplay, report)
    }
}
