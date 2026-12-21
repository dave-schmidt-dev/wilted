import CloudKit
import Foundation
import WiltedCloudKit
import WiltedCloudKitLibrary
import WiltedLibrary
import WiltedProducer
import XCTest
@testable import WiltedMac

/// TASKS row 2: the Mac binds sync to the iCloud account that owns the saved library. The account
/// controller seeds the saved owner into a transport that starts held, so no first lookup can adopt a
/// different account, and a confirmation of the saved owner opens the gate.
@MainActor
final class WiltedMacLibraryOwnerBindingTests: XCTestCase {
    private let ownerName = "_a71c-raw-icloud-owner-record"
    private let otherName = "_b82d-raw-icloud-other-record"
    private var owner: String { CloudKitAccountIdentity.token(for: ownerName) }
    private var other: String { CloudKitAccountIdentity.token(for: otherName) }

    // MARK: Seeding

    func testHydrateSeedsTheSavedOwnerForEveryStateThatNamesOne() async throws {
        let cases: [(String, LocalLibraryAccountBinding?, String?)] = [
            ("bound", try LocalLibraryAccountBinding(state: .bound, ownerToken: owner), owner),
            ("quarantined", try LocalLibraryAccountBinding(
                state: .quarantined, ownerToken: owner, candidateToken: other, reason: .ownerMismatch), owner),
            ("review without an owner", try LocalLibraryAccountBinding(
                state: .reviewRequired, candidateToken: other, reason: .unboundLibrary), nil),
            ("approved", try LocalLibraryAccountBinding(state: .approved), nil),
            ("no binding", nil, nil),
        ]
        for (name, binding, expected) in cases {
            let (account, fixture, _) = makeAccount(binding)
            account.start()
            try await eventually("\(name) seeded") { fixture.seeds.count == 1 }
            XCTAssertEqual(fixture.seeds, [expected], name)
            await account.close()
        }
    }

    func testACorruptBindingNeverSeedsAndKeepsSendingClosed() async throws {
        let fixture = WiltedMacLibraryAccountFixture()
        let account = WiltedMacLibraryAccountController(
            source: fixture.source,
            persistence: .init(load: { throw LocalLibraryAccountBindingError.corrupt }, save: { _ in }),
            isLibraryEmpty: { true })
        account.start()
        try await eventually("failed") { account.status == .failed }
        fixture.signIn(recordName: ownerName)
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertTrue(fixture.seeds.isEmpty, "an unreadable binding must not release the transport")
        XCTAssertFalse(account.gate.isOpen)
        XCTAssertEqual(account.status, .failed)
        await account.close()
    }

    // MARK: Confirmation and mismatch

    func testAFirstConfirmationOfTheBoundOwnerOpensTheGate() async throws {
        let (account, fixture, _) = makeAccount(try LocalLibraryAccountBinding(state: .bound, ownerToken: owner))
        account.start()
        try await eventually("seeded") { fixture.seeds.count == 1 }
        XCTAssertNil(account.approvedPublicationOwner)

        fixture.emit(.ownershipConfirmed) // A seeded transport confirms before it adopts anything.

        try await eventually("gate opens") { account.status == .active }
        XCTAssertTrue(account.gate.isOpen)
        XCTAssertEqual(account.approvedPublicationOwner, owner)
        XCTAssertEqual(fixture.resets, 0, "the matching owner needs no transport reset")
        await account.close()
    }

    func testAMismatchingFirstSignInFailsClosedKeepsTheCandidateAndApprovalReseedsTheTransport() async throws {
        let (account, fixture, box) = makeAccount(
            try LocalLibraryAccountBinding(state: .bound, ownerToken: owner), probe: .signedIn(token: other))
        let opening = OpeningRecord()
        account.willOpen = {
            opening.resets = fixture.resets
            opening.gateWasOpen = account.gate.isOpen
        }
        account.start()
        try await eventually("seeded") { fixture.seeds.count == 1 }

        fixture.emit(.quarantineRequired(.signIn))

        try await eventually("held for review") { account.status == .reviewRequired(.signIn) }
        XCTAssertFalse(account.gate.isOpen)
        XCTAssertNil(account.approvedPublicationOwner)
        let held = try XCTUnwrap(box.binding)
        XCTAssertEqual(held.state, .quarantined)
        XCTAssertEqual(held.ownerToken, owner, "the saved owner is kept")
        XCTAssertEqual(held.candidateToken, other, "the signed-in account is kept so approval can bind it")

        let approved = await account.approve()

        XCTAssertTrue(approved)
        XCTAssertEqual(fixture.resetOwners, [other], "the transport enforces the owner just persisted")
        XCTAssertEqual(opening.resets, 1, "the transport is re-seeded before the gate reopens")
        XCTAssertEqual(opening.gateWasOpen, false)
        XCTAssertEqual(box.binding?.state, .bound)
        XCTAssertEqual(box.binding?.ownerToken, other)
        XCTAssertEqual(account.approvedPublicationOwner, other)
        await account.close()
    }

    func testTheOriginalOwnerReturningReseedsItAndResumes() async throws {
        let quarantined = try LocalLibraryAccountBinding(
            state: .quarantined, ownerToken: owner, candidateToken: other, reason: .ownerMismatch)
        let (account, fixture, _) = makeAccount(quarantined)
        account.start()
        try await eventually("seeded") { fixture.seeds.count == 1 }
        XCTAssertEqual(fixture.seeds, [owner])

        fixture.emit(.ownershipConfirmed)

        try await eventually("resumed") { account.status == .active }
        XCTAssertEqual(fixture.resetOwners, [owner])
        await account.close()
    }

    func testTheOriginalOwnerReturningAfterAMismatchAndSignOutResumesForTheOwnerNotTheStaleCandidate() async throws {
        let (account, fixture, box) = makeAccount(
            try LocalLibraryAccountBinding(state: .bound, ownerToken: owner), probe: .signedIn(token: other))
        account.start()
        try await eventually("seeded") { fixture.seeds.count == 1 }
        fixture.emit(.quarantineRequired(.signIn))
        try await eventually("held for the other account") { box.binding?.candidateToken == other }

        fixture.emit(.quarantineRequired(.signOut))
        try await eventually("signed out") { account.status == .reviewRequired(.signOut) }
        XCTAssertNil(box.binding?.candidateToken)
        fixture.emit(.ownershipConfirmed) // The saved owner signs back in.

        try await eventually("resumed") { account.status == .active }
        XCTAssertEqual(box.binding?.state, .bound)
        XCTAssertEqual(box.binding?.ownerToken, owner, "the stale candidate is never bound")
        XCTAssertEqual(account.approvedPublicationOwner, owner)
        XCTAssertEqual(fixture.resetOwners, [owner])
        await account.close()
    }

    // MARK: The real transport

    func testAHeldCloudKitTransportConfirmsTheSavedOwnerAndOpensTheGate() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let (transport, log) = try makeTransport(server)
        let account = makeAccount(try LocalLibraryAccountBinding(state: .bound, ownerToken: owner),
                                  source: WiltedMacLibraryAccountSource.transport(transport)).account
        account.start()
        try await eventually("transport released") { await !transport.isQuarantined() }

        try await transport.verifyOwner()

        try await eventually("gate opens on the first confirmation") { account.status == .active }
        XCTAssertEqual(account.approvedPublicationOwner, owner)
        XCTAssertEqual(log.snapshot[.sendChanges] + log.snapshot[.deleteRecordsRaw], 0)
        await account.close()
    }

    func testAHeldCloudKitTransportNeverAdoptsAnotherAccountOrWrites() async throws {
        let server = InMemoryCloudKitServer(ownerToken: other)
        let (transport, log) = try makeTransport(server)
        let candidate = other
        let (account, _, box) = makeAccount(
            try LocalLibraryAccountBinding(state: .bound, ownerToken: owner),
            source: WiltedMacLibraryAccountSource.transport(transport, probe: { .signedIn(token: candidate) }))
        account.start()
        try await eventually("transport released") { await !transport.isQuarantined() }

        do { try await transport.verifyOwner(); XCTFail("expected the wrong owner to be refused") } catch {}

        try await eventually("held for review") { account.status == .reviewRequired(.signIn) }
        XCTAssertFalse(account.gate.isOpen)
        let transportHeld = await transport.isQuarantined()
        XCTAssertTrue(transportHeld)
        XCTAssertEqual(box.binding?.candidateToken, other)
        let counts = log.snapshot
        XCTAssertEqual(counts[.sendChanges] + counts[.sendChangesAtomically] + counts[.saveRecordRaw], 0)
        XCTAssertEqual(counts[.deleteRecordsRaw], 0, "no device-link deletion for the wrong account")
        let records = await server.allRecords()
        XCTAssertTrue(records.isEmpty)
        await account.close()
    }

    func testAFirstOwnerBoundFromTheProbeIsEnforcedByTheTransportBeforeItsFirstLookup() async throws {
        let server = InMemoryCloudKitServer(ownerToken: owner)
        let (transport, log) = try makeTransport(server)
        let first = owner
        var source = try XCTUnwrap(WiltedMacLibraryAccountSource.transport(transport, probe: { .signedIn(token: first) }))
        source.probeDelay = .milliseconds(20)
        source.probeMaxDelay = .milliseconds(20)
        let (account, _, box) = makeAccount(nil, source: source)
        account.start()
        try await eventually("bound from the probe") { account.status == .active }
        XCTAssertEqual(box.binding?.ownerToken, owner)

        // Before the transport has looked the account up itself, and with no change notice: only its
        // own lookup sees the other account.
        await server.switchOwner(to: other, notifyDrivers: false)
        do { try await transport.deleteDeviceLink(deviceID: "phone"); XCTFail("another account must be refused") } catch {}

        let held = await transport.isQuarantined()
        XCTAssertTrue(held, "the transport enforces the owner the controller bound")
        let counts = log.snapshot
        XCTAssertEqual(counts[.deleteRecordsRaw], 0, "no device-link deletion in the other account")
        XCTAssertEqual(counts[.sendChanges] + counts[.sendChangesAtomically] + counts[.saveRecordRaw], 0)
        await account.close()
    }

    func testABindWithoutAResetHandsTheOwnerToTheTransport() async throws {
        let (account, fixture, _) = makeAccount(nil)
        account.start()
        try await eventually("seeded") { fixture.seeds.count == 1 }

        fixture.signIn(recordName: ownerName) // Empty library: the first owner is bound.

        try await eventually("bound") { account.status == .active }
        XCTAssertEqual(fixture.boundOwners, [owner])
        XCTAssertEqual(fixture.resets, 0)
        await account.close()
    }

    // MARK: Helpers

    private final class BindingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: LocalLibraryAccountBinding?
        init(_ value: LocalLibraryAccountBinding?) { self.value = value }
        var binding: LocalLibraryAccountBinding? { lock.withLock { value } }
        func save(_ next: LocalLibraryAccountBinding) { lock.withLock { value = next } }
    }

    /// What the controller saw when it was about to reopen the gate.
    private final class OpeningRecord: @unchecked Sendable {
        var resets: Int?
        var gateWasOpen: Bool?
    }

    private func makeAccount(
        _ binding: LocalLibraryAccountBinding?, probe: WiltedMacLibraryAccountProbeResult? = nil,
        source: WiltedMacLibraryAccountSource? = nil
    ) -> (account: WiltedMacLibraryAccountController, fixture: WiltedMacLibraryAccountFixture, box: BindingBox) {
        let fixture = WiltedMacLibraryAccountFixture()
        fixture.probeDelay = .seconds(30) // These tests drive the signals; the timed check stays out of the way.
        if let probe { fixture.answerProbe(probe) }
        let box = BindingBox(binding)
        let account = WiltedMacLibraryAccountController(
            source: source ?? fixture.source,
            persistence: .init(load: { box.binding }, save: { box.save($0) }), isLibraryEmpty: { true })
        return (account, fixture, box)
    }

    private func makeTransport(_ server: InMemoryCloudKitServer) throws -> (CloudKitLibraryTransport, CloudKitDriverCallLog) {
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
            awaitingOwnerSeed: true)
        return (transport, log)
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for \(what)")
    }
}

