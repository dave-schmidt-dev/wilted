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
    func start() async throws { try await counted.verifyOwner() }

    var observation: DeviceObservation { DeviceObservation(driver: driverLog.snapshot, app: counted.snapshot) }
}

/// The canonical command round, counted where the driver sees it: a phone and a Mac, each a real
/// `CloudKitLibraryTransport`, share one owner and one in-memory server. The phone sends three
/// decision intents, the Mac polls and publishes three outcomes, the phone reads them, then the
/// phone sends the same three intents again (a replay after a lost acknowledgement).
///
/// Driver operations are not network requests, because CKSyncEngine may split or merge them, and
/// live traffic is unmeasured. The counts below are what this fixture measured, pinned so a later
/// change that adds or removes driver operations must move them on purpose.
final class CommandRoundCharacterizationTests: XCTestCase {
    private let created = Date(timeIntervalSince1970: 1_000)

    private static let queue = "addPendingRecordZoneChanges(requested 1)"
    private static let flush = "sendChanges(requested 1)"
    /// One intent or outcome written: it is queued, then flushed.
    private static let write = [queue, flush]
    private static func fetch(_ requested: Int, _ returned: Int) -> String {
        "fetchRecordsIfPresent(requested \(requested), returned \(returned))"
    }

    // measured at 5f57223d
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

    // measured at 5f57223d
    static let measuredReplay = RoundObservation(
        phone: DeviceObservation(
            driver: CloudKitDriverCounts(
                calls: [.currentAccountIdentity: 6, .ensureZone: 6, .sendChanges: 6, .addPendingRecordZoneChanges: 6],
                records: [.sendChanges: 6, .addPendingRecordZoneChanges: 6]),
            app: LibraryTransportCallCounts(calls: ["send(intent)": 3]),
            recordCalls: Array([write, write, write, write, write, write].joined())),
        mac: DeviceObservation(driver: CloudKitDriverCounts(calls: [:]), app: LibraryTransportCallCounts(calls: [:])))

    private func decisions() throws -> [LibraryIntent] {
        [
            try .keep(entryID: item("ep-1"), deviceID: "phone", createdAt: created, id: "d-1"),
            try .skip(entryID: item("ep-2"), deviceID: "phone", createdAt: created, id: "d-2"),
            try .markDone(entryID: item("ep-3"), deviceID: "phone", createdAt: created, id: "d-3"),
        ]
    }

    func testPhoneDecisionsMacOutcomesAndTheReplayKeepTheirMeasuredCosts() async throws {
        let server = InMemoryCloudKitServer()
        let phone = try CountedDevice(deviceID: "phone", writer: false, server: server)
        let mac = try CountedDevice(deviceID: "mac", writer: true, server: server)
        let intents = try decisions()
        try await phone.start()
        try await mac.start()
        await mac.counted.track(devices: ["phone"], entries: [])

        func phase(_ body: () async throws -> Void) async throws -> RoundObservation {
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

        let round = try await phase {
            for intent in intents { try await phone.counted.send(intent: intent) }
            let polled = try await mac.counted.poll([.intents])
            XCTAssertEqual(Set(polled.intents.map(\.id)), Set(intents.map(\.id)), "the Mac read all three decisions")
            for intent in intents { try await mac.counted.publishIntentOutcome(.applied(for: intent, at: created)) }
            let outcomes = try await phone.counted.intentOutcomes()
            XCTAssertEqual(outcomes.map(\.intentID).sorted(), intents.map(\.id).sorted(), "the phone read all three outcomes")
        }
        let replay = try await phase {
            for intent in intents { try await phone.counted.send(intent: intent) }
        }

        let report = """
            command round observed:\(round)
            command round expected:\(Self.measuredRound)
            replay observed:\(replay)
            replay expected:\(Self.measuredReplay)
            """
        XCTAssertEqual(round, Self.measuredRound, report)
        XCTAssertEqual(replay, Self.measuredReplay, report)
    }
}
