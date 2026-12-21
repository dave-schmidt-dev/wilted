import Foundation
import WiltedCloudKit
import WiltedCloudKitTestSupport
import WiltedLibrary
import XCTest
@testable import WiltedCloudKitLibrary

/// The Mac transport is constructed held and learns the saved owner before its first lookup, so it
/// can never adopt an account the library does not belong to (TASKS row 2).
final class CloudKitOwnerBindingTests: XCTestCase {
    private let owner = CloudKitAccountIdentity.token(for: "owner-a")
    private let other = CloudKitAccountIdentity.token(for: "owner-b")

    func testAHeldTransportLooksUpWritesAndDeletesNothingBeforeSeeding() async throws {
        let server = InMemoryCloudKitServer(ownerToken: other)
        let device = try makeDevice(server, awaitingOwnerSeed: true)

        await XCTAssertThrowsErrorAsync(try await device.transport.verifyOwner()) { _ in }
        await XCTAssertThrowsErrorAsync(try await device.transport.publishPublication(self.publication())) { _ in }
        await XCTAssertThrowsErrorAsync(try await device.transport.deleteDeviceLink(deviceID: "phone")) { _ in }
        let held = await device.transport.isQuarantined()
        XCTAssertTrue(held)
        assertNoWrites(device)
        XCTAssertEqual(device.log.snapshot[.currentAccountIdentity], 0, "a held transport makes no owner lookup")
        let records = await server.allRecords()
        XCTAssertTrue(records.isEmpty)
    }

    func testSeedingTheSignedInOwnerConfirmsItOnTheFirstLookup() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        var signals = device.transport.accountChanges.makeAsyncIterator()

        await device.transport.seedKnownOwner(owner)
        try await device.transport.verifyOwner()

        let signal = await signals.next()
        XCTAssertEqual(signal, .ownershipConfirmed)
        let verified = await device.transport.verifiedOwnerToken()
        XCTAssertEqual(verified, owner)
        try await device.transport.publishPublication(publication())
        let records = await server.allRecords()
        XCTAssertFalse(records.isEmpty, "the owner's own writes go through")
    }

    func testSeedingAnotherOwnerQuarantinesTheFirstLookupWithZeroWrites() async throws {
        let server = InMemoryCloudKitServer(ownerToken: other)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        var signals = device.transport.accountChanges.makeAsyncIterator()

        await device.transport.seedKnownOwner(owner)
        await XCTAssertThrowsErrorAsync(try await device.transport.verifyOwner()) { _ in }

        let signal = await signals.next()
        XCTAssertEqual(signal, .quarantineRequired(.signIn))
        let held = await device.transport.isQuarantined()
        XCTAssertTrue(held)
        await XCTAssertThrowsErrorAsync(try await device.transport.publishPublication(self.publication())) { _ in }
        await XCTAssertThrowsErrorAsync(try await device.transport.deleteDeviceLink(deviceID: "phone")) { _ in }
        assertNoWrites(device)
        let records = await server.allRecords()
        XCTAssertTrue(records.isEmpty)
    }

    func testSeedingNoOwnerKeepsTheFirstOwnerAdoptionPath() async throws {
        let server = InMemoryCloudKitServer(ownerToken: other)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        var signals = device.transport.accountChanges.makeAsyncIterator()

        await device.transport.seedKnownOwner(nil)
        try await device.transport.verifyOwner()

        let signal = await signals.next()
        XCTAssertEqual(signal, .ownershipAdopted(token: other))
        let verified = await device.transport.verifiedOwnerToken()
        XCTAssertEqual(verified, other)
    }

    func testTheSeedIsTakenOnceAndAnAccountChangeDuringTheHoldIsResolvedAfterIt() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        var signals = device.transport.accountChanges.makeAsyncIterator()
        await server.switchOwner(to: other)
        try await Task.sleep(for: .milliseconds(50))

        await device.transport.seedKnownOwner(owner)
        await device.transport.seedKnownOwner(other)

        let signal = await signals.next()
        XCTAssertEqual(signal, .quarantineRequired(.switchAccounts), "the held change is judged against the first seed")
        assertNoWrites(device)
    }

    func testAChangeArrivingDuringTheHeldReplayIsResolvedAfterTheOlderHeldChanges() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        await server.switchOwner(to: other)
        await server.switchOwner(to: owner)
        try await Task.sleep(for: .milliseconds(50))

        let transport = device.transport
        let seed = owner
        let seeding = Task { await transport.seedKnownOwner(seed) }
        await server.switchOwner(to: other) // Newer than both held changes; arrives while they replay.
        await seeding.value
        try await Task.sleep(for: .milliseconds(50))

        let held = await device.transport.isQuarantined()
        XCTAssertTrue(held, "the newest change (another account) decides the final state")
        assertNoWrites(device)
    }

    func testABoundOwnerIsEnforcedWhenTheTransportHadNoneAndAnotherAccountSignsIn() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        await device.transport.seedKnownOwner(nil)
        await device.transport.bindKnownOwner(owner)

        // No change notice reaches the transport; only its own lookup sees the other account.
        await server.switchOwner(to: other, notifyDrivers: false)
        await XCTAssertThrowsErrorAsync(try await device.transport.deleteDeviceLink(deviceID: "phone")) { _ in }

        let held = await device.transport.isQuarantined()
        XCTAssertTrue(held)
        assertNoWrites(device)
    }

    func testBindingAnOwnerNeverReplacesOneTheTransportAlreadyKnows() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        await device.transport.seedKnownOwner(owner)
        await device.transport.bindKnownOwner(other)

        try await device.transport.verifyOwner()
        let held = await device.transport.isQuarantined()
        XCTAssertFalse(held, "the seeded owner still matches the signed-in account")
    }

    func testASeededOwnerHoldsALaterAccountChangeWithZeroWrites() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        await device.transport.seedKnownOwner(owner)
        try await device.transport.verifyOwner()

        await server.switchOwner(to: other)
        let held = await waitUntil { await device.transport.isQuarantined() }
        XCTAssertTrue(held)
        await XCTAssertThrowsErrorAsync(try await device.transport.publishPublication(self.publication())) { _ in }
        await XCTAssertThrowsErrorAsync(try await device.transport.deleteDeviceLink(deviceID: "phone")) { _ in }
        assertNoWrites(device)
    }

    func testResetReseedsTheApprovedOwnerAndAMismatchHoldsAgain() async throws {
        let server = InMemoryCloudKitServer(ownerToken: other)
        let device = try makeDevice(server, awaitingOwnerSeed: true)
        var signals = device.transport.accountChanges.makeAsyncIterator()
        await device.transport.seedKnownOwner(owner)
        await XCTAssertThrowsErrorAsync(try await device.transport.verifyOwner()) { _ in }
        _ = await signals.next()

        await device.transport.resetAfterAccountChange(knownOwner: other)
        try await device.transport.verifyOwner()
        let confirmed = await signals.next()
        XCTAssertEqual(confirmed, .ownershipConfirmed, "the reset owner is enforced, not re-adopted")

        await device.transport.resetAfterAccountChange(knownOwner: owner)
        await XCTAssertThrowsErrorAsync(try await device.transport.verifyOwner()) { _ in }
        let held = await device.transport.isQuarantined()
        XCTAssertTrue(held, "a reset to a different owner still holds the signed-in account")
    }

    func testAReviewHoldOutlivesTheSeedUntilReset() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let device = try makeDevice(server, awaitingOwnerSeed: true, initialReviewHold: true)
        await device.transport.seedKnownOwner(owner)
        let held = await device.transport.isQuarantined()
        XCTAssertTrue(held)
        await device.transport.resetAfterAccountChange(knownOwner: owner)
        let released = await device.transport.isQuarantined()
        XCTAssertFalse(released)
    }

    // MARK: Helpers

    private struct Device {
        let transport: CloudKitLibraryTransport
        let log: CloudKitDriverCallLog
    }

    private func makeDevice(_ server: InMemoryCloudKitServer, awaitingOwnerSeed: Bool,
                            initialReviewHold: Bool = false) throws -> Device {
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
            initialReviewHold: initialReviewHold, awaitingOwnerSeed: awaitingOwnerSeed)
        return Device(transport: transport, log: log)
    }

    private func assertNoWrites(_ device: Device, file: StaticString = #filePath, line: UInt = #line) {
        let counts = device.log.snapshot
        for method in [CloudKitDriverMethod.sendChanges, .sendChangesAtomically, .saveRecordRaw, .deleteRecordsRaw] {
            XCTAssertEqual(counts[method], 0, "\(method.rawValue) must not run", file: file, line: line)
        }
    }

    private func publication() throws -> LibraryPublication {
        try LibraryPublication(id: "operation-1", publishedAt: Date(timeIntervalSince1970: 1_000), writerDeviceID: "mac")
    }

    private func waitUntil(_ predicate: @escaping @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<250 {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }
}
