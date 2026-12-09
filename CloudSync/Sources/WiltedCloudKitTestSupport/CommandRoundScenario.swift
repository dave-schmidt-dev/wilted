import CloudKit
import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary

// The canonical command round, shared so peer feature tests can add assertions without copying it.
//
// This file is also compiled straight into the WiltedMacTests and WiltediOSTests bundles, so it
// imports only CloudKit, Foundation, WiltedCloudKit, WiltedCloudKitLibrary, WiltedLibrary and
// WiltedDomain. Driver operations are not network requests, because CKSyncEngine may split or merge
// them, and live traffic is unmeasured.

/// What one device's driver and app-facing transport counted over one phase of the round.
public struct CommandRoundDeviceObservation: Equatable, Sendable, CustomStringConvertible {
    public var driver: CloudKitDriverCounts
    public var app: LibraryTransportCallCounts
    /// The driver calls that carried or returned records, in order, as `method(requested N, returned M)`.
    /// `driver` equality compares per-method aggregates only; compare this to pin per-call values.
    public var recordCalls: [String]

    public init(driver: CloudKitDriverCounts, app: LibraryTransportCallCounts, recordCalls: [String] = []) {
        self.driver = driver
        self.app = app
        self.recordCalls = recordCalls
    }

    /// `driver` already prints its per-call entries, so `recordCalls` is not printed again.
    public var description: String { "driver[\(driver)] app[\(app)]" }
}

/// Both devices over one phase.
public struct CommandRoundObservation: Equatable, Sendable, CustomStringConvertible {
    public var phone: CommandRoundDeviceObservation
    public var mac: CommandRoundDeviceObservation

    public init(phone: CommandRoundDeviceObservation, mac: CommandRoundDeviceObservation) {
        self.phone = phone
        self.mac = mac
    }

    public var description: String { "\n  phone: \(phone)\n  mac:   \(mac)" }
}

/// A clock the test advances by hand, so a `TransportGate` wait is deterministic.
public final class CommandRoundClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Date

    public init(_ start: Date = Date(timeIntervalSince1970: 2_000)) { now = start }

    public var date: Date { lock.withLock { now } }
    public func advance(_ seconds: TimeInterval) { lock.withLock { now = now.addingTimeInterval(seconds) } }
}

/// One device wired the way the app wires it: counting(throttled(cloudKit)). A real
/// `CloudKitLibraryTransport` over an in-memory driver, wrapped in the `ThrottledLibraryTransport`
/// the app puts around it, with the counter outside so it counts what the app asked for. The gate
/// uses the given clock and no jitter, so a run is deterministic.
public struct CommandRoundDevice: Sendable {
    public let transport: CloudKitLibraryTransport
    public let throttled: ThrottledLibraryTransport
    public let counted: CountingLibraryTransport
    public let driverLog: CloudKitDriverCallLog

    public init(deviceID: String, writer: Bool, server: InMemoryCloudKitServer, clock: CommandRoundClock) throws {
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
        throttled = ThrottledLibraryTransport(wrapping: transport, gate: TransportGate(clock: { clock.date }, jitter: { _ in 0 }))
        counted = CountingLibraryTransport(throttled)
        driverLog = log
    }

    /// The launch check the app makes before any write: it learns the signed-in owner. Not part of a round.
    /// It also waits for the transport's event subscription, which starts in its own task, so that call
    /// lands before a round is counted rather than inside it.
    public func start() async throws {
        try await counted.verifyOwner()
        guard await driverLog.waitForCalls(.events) else { throw CloudKitDriverStartupTimeout(method: .events) }
    }

    public var observation: CommandRoundDeviceObservation {
        CommandRoundDeviceObservation(driver: driverLog.snapshot, app: counted.snapshot)
    }
}

/// A phone and a Mac sharing one owner and one in-memory server, plus the three decisions the round carries.
public struct CommandRoundScenario: Sendable {
    public let server: InMemoryCloudKitServer
    public let phone: CommandRoundDevice
    public let mac: CommandRoundDevice
    public let clock: CommandRoundClock
    public let created: Date
    /// The three decision intents the phone sends: keep, skip and mark done.
    public let intents: [LibraryIntent]

    /// Starts both devices (the launch owner check) and tells the Mac which phone to read.
    public init(clock: CommandRoundClock = CommandRoundClock(), created: Date = Date(timeIntervalSince1970: 1_000)) async throws {
        let server = InMemoryCloudKitServer()
        let phone = try CommandRoundDevice(deviceID: "phone", writer: false, server: server, clock: clock)
        let mac = try CommandRoundDevice(deviceID: "mac", writer: true, server: server, clock: clock)
        try await phone.start()
        try await mac.start()
        await mac.counted.track(devices: ["phone"], entries: [])
        self.server = server
        self.phone = phone
        self.mac = mac
        self.clock = clock
        self.created = created
        intents = [
            try .keep(entryID: ItemID(rawValue: "ep-1"), deviceID: "phone", createdAt: created, id: "d-1"),
            try .skip(entryID: ItemID(rawValue: "ep-2"), deviceID: "phone", createdAt: created, id: "d-2"),
            try .markDone(entryID: ItemID(rawValue: "ep-3"), deviceID: "phone", createdAt: created, id: "d-3"),
        ]
    }

    /// The applied outcomes the Mac publishes for `intents`.
    public func outcomes() throws -> [IntentOutcome] { try intents.map { try .applied(for: $0, at: created) } }

    /// Runs `body` and returns what each device's driver and app calls did during it.
    public func phase(_ body: () async throws -> Void) async throws -> CommandRoundObservation {
        let before = (phone: phone.observation, mac: mac.observation)
        try await body()
        let after = (phone: phone.observation, mac: mac.observation)
        func delta(_ before: CommandRoundDeviceObservation, _ after: CommandRoundDeviceObservation) -> CommandRoundDeviceObservation {
            let driver = after.driver.since(before.driver)
            return CommandRoundDeviceObservation(driver: driver, app: after.app.since(before.app),
                                                 recordCalls: driver.recordCalls.map(\.description))
        }
        return CommandRoundObservation(phone: delta(before.phone, after.phone), mac: delta(before.mac, after.mac))
    }

    /// The phone sends the three decisions in one batch; every result must be a success.
    public func phoneSendsDecisions() async throws -> [String: Result<Void, Error>] {
        try await phone.counted.send(intents: intents)
    }

    /// The Mac polls once for intents and returns the ids it read.
    public func macPolls() async throws -> Set<String> {
        Set(try await mac.counted.poll([.intents]).intents.map(\.id))
    }

    /// The Mac publishes the applied outcome for every decision in one batch.
    public func macPublishesOutcomes() async throws -> [String: Result<Void, Error>] {
        try await mac.counted.publishIntentOutcomes(try outcomes())
    }

    /// The phone reads the outcomes the Mac published.
    public func phoneReadsOutcomes() async throws -> [IntentOutcome] { try await phone.counted.intentOutcomes() }

    /// The full round: send, poll, publish, read. Returns the ids the Mac read, the per-record results of
    /// both batches and the outcomes the phone read, so a caller can add its own assertions.
    @discardableResult
    public func runRound() async throws -> RoundResults {
        let sent = try await phoneSendsDecisions()
        let polled = try await macPolls()
        let published = try await macPublishesOutcomes()
        let read = try await phoneReadsOutcomes()
        return RoundResults(sent: sent, polled: polled, published: published, outcomesRead: read)
    }

    /// The replay after a lost acknowledgement: the phone sends the same three intents again and the Mac
    /// publishes the same three outcomes again.
    @discardableResult
    public func runReplay() async throws -> RoundResults {
        let sent = try await phoneSendsDecisions()
        let published = try await macPublishesOutcomes()
        return RoundResults(sent: sent, polled: [], published: published, outcomesRead: [])
    }

    /// What `runRound` and `runReplay` saw.
    public struct RoundResults: Sendable {
        public var sent: [String: Result<Void, Error>]
        public var polled: Set<String>
        public var published: [String: Result<Void, Error>]
        public var outcomesRead: [IntentOutcome]

        /// Whether every per-record result in both batches succeeded.
        public var allSucceeded: Bool {
            (Array(sent.values) + Array(published.values)).allSatisfy { if case .success = $0 { true } else { false } }
        }
    }

    /// An action to script as a record failure's `beforeFailing` hook: it switches the account under
    /// `device` and waits until that transport has noticed and quarantined itself.
    public func switchOwnerAction(for device: CommandRoundDevice) -> @Sendable () async -> Void {
        let server = server
        let transport = device.transport
        return {
            await server.switchOwner(to: "sha256:another-account")
            for _ in 0..<500 where await !transport.isQuarantined() { try? await Task.sleep(nanoseconds: 2_000_000) }
        }
    }

    /// Records of one type, across every zone and owner the server holds.
    public func allRecords(ofType type: LibraryRecordType) async -> [CKRecord] {
        await server.allRecords().filter { $0.recordType == type.rawValue }
    }
}
