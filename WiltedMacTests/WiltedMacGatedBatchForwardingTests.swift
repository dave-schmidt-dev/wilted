import CloudKit
import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedDomain
import WiltedLibrary
import XCTest
@testable import WiltedMac

/// A batch of outcomes must reach CloudKit as one records request and one index request through
/// the same wrappers the app builds: the throttle outside, the account gate inside, the transport last.
final class WiltedMacGatedBatchForwardingTests: XCTestCase {
    func testThreeOutcomesTakeOneRecordsRequestAndOneIndexRequestThroughGateThrottleAndTransport() async throws {
        let server = InMemoryCloudKitServer()
        let outbox = CloudKitLibraryOutbox()
        let log = CloudKitDriverCallLog()
        let zone = LibraryRecordMapper().zoneID
        let factory: CloudKitEngineDriverFactory = { state in
            CountingCloudKitDriver(
                inner: InMemoryCloudKitDriver(server: server, zoneID: zone, stateData: state,
                                              recordProvider: { outbox.record(for: $0) }),
                log: log)
        }
        let transport = try CloudKitLibraryTransport(
            deviceID: "mac", isLibraryWriter: true, driver: try factory(nil), driverFactory: factory, outbox: outbox,
            knownOwnerToken: InMemoryCloudKitServer.defaultOwnerToken)
        let gate = WiltedMacLibraryAccountGate(open: true)
        let throttled = ThrottledLibraryTransport(
            wrapping: WiltedMacAccountGatedLibraryTransport(inner: transport, gate: gate),
            gate: TransportGate(clock: { Date(timeIntervalSince1970: 2_000) }, jitter: { _ in 0 }))
        try await transport.verifyOwner()

        let created = Date(timeIntervalSince1970: 1_000)
        let outcomes = try (1...3).map { number in
            try IntentOutcome.applied(
                for: .keep(entryID: ItemID(rawValue: "ep-\(number)"), deviceID: "phone", createdAt: created, id: "d-\(number)"),
                at: created)
        }
        let before = log.snapshot
        let results = try await throttled.publishIntentOutcomes(outcomes)
        let delta = log.snapshot.since(before)

        XCTAssertEqual(Set(results.keys), ["d-1", "d-2", "d-3"])
        for (id, result) in results { XCTAssertNoThrow(try result.get(), id) }
        XCTAssertEqual(delta.requested(for: .addPendingRecordZoneChanges), [3, 1], "three records, then one index")
        XCTAssertEqual(delta.calls[.sendChanges], 2, "one records request and one index request")
    }
}
